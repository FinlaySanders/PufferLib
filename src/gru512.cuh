/* NH_GRU512: the h512 inference minGRU layer as one kernel per layer: a CTA owns 16 rows x 32 hidden units and computes their hidden,
   gate and proj columns (12 n8 tiles) with mma.m16n8k16 over k in order into fp32 (the cuBLAS order), rounds to bf16 like the GEMM
   output, then applies mingru_gate's arithmetic and writes out and the state row (agent order like gru5). Weights are packed per
   version so each lane's B fragments for a tile are contiguous. */
#define G512_RB 16
__host__ __device__ constexpr long g512_layer_words(int H) { return (long)(3 * H / 8) * (H / 16) * 32 * 2; } /* n8 tiles x k16 steps x lanes x 2 regs */
/* packed[l][j][s][lane][2]: n8 tile j, k16 step s; reg 0 = W(n = j*8 + g, k = s*16 + 2t, 2t+1), reg 1 = k + 8 */
template <int H>
__global__ void g512_pack_kernel(unsigned* __restrict__ packed, const precision_t* __restrict__ W, int l) {
    constexpr int KS = H / 16; constexpr long LW = g512_layer_words(H);
    long i = blockIdx.x * (long)blockDim.x + threadIdx.x; if (i >= LW) return;
    int q = i & 1, lane = (i >> 1) & 31, s = (i >> 6) % KS, j = i / (2 * 32 * KS);
    int g = lane >> 2, t = lane & 3, n = j * 8 + g, k = s * 16 + 2 * t + 8 * q;
    unsigned lo = __bfloat16_as_ushort(W[(long)n * H + k]), hi = __bfloat16_as_ushort(W[(long)n * H + k + 1]);
    packed[l * LW + i] = lo | (hi << 16);
}
template <int H, int HB>
__global__ void __launch_bounds__(3 * HB * 4) g512_kernel(const precision_t* __restrict__ x_in, const unsigned* __restrict__ packed, precision_t* state, long lstride, precision_t* out, int layer,
        const int* __restrict__ aidx, const float* __restrict__ aterm, const int* __restrict__ att, precision_t* ainit, long ainit_stride, int ahz, long aoff) {
    /* CTA = 16 rows x HB hidden units: 3 * HB / 8 warps, one n8 tile each (hidden, gate, proj columns of the same units); B fragments
       stream in chunks of 8 k steps; the state row is read before the mma chain */
    constexpr int XL = H + 8, CL = 3 * HB + 4, NT = 3 * HB / 8, THREADS = 32 * NT, NE = G512_RB * HB, EPT = (NE + THREADS - 1) / THREADS, CH = 8, KS = H / 16; constexpr long LW = g512_layer_words(H);
    __shared__ __align__(16) precision_t xs[G512_RB][XL];
    __shared__ __align__(16) float cs[G512_RB][CL];
    int m0 = blockIdx.x * G512_RB, h0 = blockIdx.y * HB, t = threadIdx.x, warp = t >> 5, lane = t & 31, g = lane >> 2, tg = lane & 3;
    int part = warp / (HB / 8), sub = warp % (HB / 8), j = part * (H / 8) + (h0 >> 3) + sub;
    const uint2* pb = (const uint2*)(packed + layer * LW) + ((long)j * KS) * 32 + lane;
    precision_t sv[EPT]; long si[EPT]; bool keep[EPT];
    #pragma unroll
    for (int e = 0; e < EPT; e++) { int i = t + e * THREADS; keep[e] = false; sv[e] = from_float(0.0f); si[e] = 0;
        if (i < NE) { int r = i / HB, hh = i % HB, row = m0 + r, srow = row; bool zero = false;
            if (aidx) { int a = aidx[row]; srow = a < 0 ? 0 : a; zero = a < 0 || aterm[row] != 0.0f; keep[e] = a >= 0; } else keep[e] = true;
            si[e] = (long)layer * lstride + (long)srow * H + h0 + hh; sv[e] = zero ? from_float(0.0f) : state[si[e]];
            if (aidx && ainit && keep[e] && att[row] % ahz == 0) ainit[(long)(att[row] / ahz) * ainit_stride + layer * aoff + (long)srow * H + h0 + hh] = sv[e]; } }
    uint2 bq[CH];
    #pragma unroll
    for (int s = 0; s < CH; s++) bq[s] = pb[s * 32];
    for (int i = t; i < G512_RB * H / 8; i += THREADS) { int r = i / (H / 8), c = (i % (H / 8)) * 8; *(uint4*)&xs[r][c] = *(const uint4*)&x_in[(long)(m0 + r) * H + c]; }
    __syncthreads();
    float d[4] = {0.f, 0.f, 0.f, 0.f};
    #pragma unroll
    for (int c0 = 0; c0 < KS; c0 += CH) {
        uint2 bn[CH];
        if (c0 + CH < KS) {
            #pragma unroll
            for (int s = 0; s < CH; s++) bn[s] = pb[(c0 + CH + s) * 32];
        }
        #pragma unroll
        for (int s = 0; s < CH; s++) {
            int ks = c0 + s; unsigned a[4];
            a[0] = *(const unsigned*)&xs[g][ks * 16 + 2 * tg];
            a[1] = *(const unsigned*)&xs[g + 8][ks * 16 + 2 * tg];
            a[2] = *(const unsigned*)&xs[g][ks * 16 + 2 * tg + 8];
            a[3] = *(const unsigned*)&xs[g + 8][ks * 16 + 2 * tg + 8];
            gru5_mma(d, a, bq[s].x, bq[s].y);
        }
        if (c0 + CH < KS) {
            #pragma unroll
            for (int s = 0; s < CH; s++) bq[s] = bn[s];
        }
    }
    int c = part * HB + sub * 8 + 2 * tg;
    cs[g][c] = d[0]; cs[g][c + 1] = d[1]; cs[g + 8][c] = d[2]; cs[g + 8][c + 1] = d[3];
    __syncthreads();
    #pragma unroll
    for (int e = 0; e < EPT; e++) { int i = t + e * THREADS; if (i >= NE) break;
        int r = i / HB, hh = i % HB, row = m0 + r;
        float hidden = to_float(from_float(cs[r][hh]));
        float gate = to_float(from_float(cs[r][HB + hh]));
        float proj = to_float(from_float(cs[r][2 * HB + hh]));
        float st = to_float(sv[e]);
        float x = to_float(xs[r][h0 + hh]);
        float z = sigmoid(gate);
        float h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
        float h_out = lerp(st, h_tilde, z);
        if (keep[e]) state[si[e]] = from_float(h_out);
        float sg = sigmoid(proj);
        out[(long)row * H + h0 + hh] = from_float(sg * h_out + (1.0f - sg) * x);
    }
}
static void g512_pack(unsigned* packed, const precision_t* const* W, int L, cudaStream_t st, int H) {
    for (int l = 0; l < L; l++) { if (H == 1024) g512_pack_kernel<1024><<<(unsigned)((g512_layer_words(1024) + 255) / 256), 256, 0, st>>>(packed, W[l], l);
        else g512_pack_kernel<512><<<(unsigned)((g512_layer_words(512) + 255) / 256), 256, 0, st>>>(packed, W[l], l); }
}
static void g512_launch(const precision_t* x, const unsigned* packed, precision_t* state, long lstride, precision_t* out, int B, int layer, cudaStream_t st, int H,
        const int* aidx = NULL, const float* aterm = NULL, const int* att = NULL, precision_t* ainit = NULL, long ainit_stride = 0, int ahz = 1, long aoff = 0) {
    static int hb = getenv("NH_GRU512") ? atoi(getenv("NH_GRU512")) : 32; /* hidden units per CTA: 32, 16 or 8 (32: masked 256-row forwards -3%, MJ neutral) */
    assert(B % G512_RB == 0 && (H == 512 || H == 1024));
    int hbv = hb == 32 ? 32 : hb == 8 ? 8 : 16; dim3 grid(B / G512_RB, H / hbv);
#define G512_GO(H_, HB_) g512_kernel<H_, HB_><<<grid, 3 * HB_ * 4, 0, st>>>(x, packed, state, lstride, out, layer, aidx, aterm, att, ainit, ainit_stride, ahz, aoff)
    if (H == 1024) { if (hbv == 32) G512_GO(1024, 32); else if (hbv == 8) G512_GO(1024, 8); else G512_GO(1024, 16); }
    else { if (hbv == 32) G512_GO(512, 32); else if (hbv == 8) G512_GO(512, 8); else G512_GO(512, 16); }
#undef G512_GO
}
