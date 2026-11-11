/* NH_GRU_STACK v5: the inference minGRU stack in one kernel of 1024 threads (16 rows): mma.m16n8k16 over k in order into one fp32
   accumulator (the cuBLAS order for K = hidden), bf16 rounding like the GEMM output, then mingru_gate's arithmetic, one element per
   thread. Weights are packed per weight version so each lane's fragments are one contiguous 32-byte load. */
#define GRU5_RB 16
#define GRU5_H 64
#define GRU5_NT8 (3 * GRU5_H / 8)
#define GRU5_KS (GRU5_H / 16)
/* packed[l][j][lane][s][2]: n8 tile j, k16 step s; reg 0 = B(k = s*16 + 2t, 2t+1; n = j*8 + g), reg 1 = k + 8 (B = W^T) */
__global__ void gru5_pack_kernel(unsigned* __restrict__ packed, const precision_t* __restrict__ W, int l) {
    int i = blockIdx.x * blockDim.x + threadIdx.x; if (i >= GRU5_NT8 * 32 * GRU5_KS * 2) return;
    int q = i & 1, s = (i >> 1) % GRU5_KS, lane = (i / (2 * GRU5_KS)) & 31, j = i / (2 * GRU5_KS * 32);
    int g = lane >> 2, t = lane & 3, n = j * 8 + g, k = s * 16 + 2 * t + 8 * q;
    unsigned lo = __bfloat16_as_ushort(W[(long)n * GRU5_H + k]), hi = __bfloat16_as_ushort(W[(long)n * GRU5_H + k + 1]);
    packed[(long)l * GRU5_NT8 * 32 * GRU5_KS * 2 + i] = lo | (hi << 16);
}
__device__ __forceinline__ void gru5_mma(float* d, const unsigned* a, unsigned b0, unsigned b1) {
    asm volatile("mma.sync.aligned.m16n8k16.row.col.f32.bf16.bf16.f32 {%0,%1,%2,%3}, {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};"
        : "+f"(d[0]), "+f"(d[1]), "+f"(d[2]), "+f"(d[3]) : "r"(a[0]), "r"(a[1]), "r"(a[2]), "r"(a[3]), "r"(b0), "r"(b1));
}
template <int L>
__global__ void __launch_bounds__(1024) gru5_kernel(const precision_t* __restrict__ x_in, const uint4* __restrict__ packed, precision_t* state, long lstride, precision_t* out,
        const int* __restrict__ aidx, const float* __restrict__ aterm, const int* __restrict__ att, precision_t* ainit, long ainit_stride, int ahz, long aoff) {
    /* aidx: agent-order mode - state rows are agents (state = the scheduler's full state, lstride = agents x H); padded or terminal rows start at zero;
       the horizon-start snapshot into ainit replaces sched_pre; stores go back to the agent's row, so no sched_post scatter */
    constexpr int H = GRU5_H, XL = H + 8, CL = 3 * H + 4, PL = GRU5_NT8 * 32 * GRU5_KS * 2 / 4; /* uint4 per layer */
    __shared__ __align__(16) precision_t xs[GRU5_RB][XL];
    __shared__ __align__(16) precision_t ss[L][GRU5_RB][H];
    __shared__ __align__(16) float cs[GRU5_RB][CL];
    int m0 = blockIdx.x * GRU5_RB, t = threadIdx.x, warp = t >> 5, lane = t & 31, g = lane >> 2, tg = lane & 3;
    int r = t >> 6, h = t & 63;
    uint4 bw[2], bn[2];
    if (warp < GRU5_NT8) { bw[0] = packed[(warp * 32 + lane) * 2]; bw[1] = packed[(warp * 32 + lane) * 2 + 1]; }
    xs[r][h] = x_in[(long)(m0 + r) * H + h];
    int srow = m0 + r; bool zero = false;
    if (aidx) { int a = aidx[m0 + r]; srow = a < 0 ? 0 : a; zero = a < 0 || aterm[m0 + r] != 0.0f; }
    #pragma unroll
    for (int l = 0; l < L; l++) { precision_t v = zero ? from_float(0.0f) : state[l * lstride + (long)srow * H + h]; ss[l][r][h] = v;
        if (aidx && ainit && aidx[m0 + r] >= 0 && att[m0 + r] % ahz == 0) ainit[(long)(att[m0 + r] / ahz) * ainit_stride + l * aoff + (long)srow * H + h] = v; }
    __syncthreads();
    #pragma unroll
    for (int l = 0; l < L; l++) {
        if (warp < GRU5_NT8) {
            if (l + 1 < L) { const uint4* pn = packed + (long)(l + 1) * PL; bn[0] = pn[(warp * 32 + lane) * 2]; bn[1] = pn[(warp * 32 + lane) * 2 + 1]; }
            float d[4] = {0.f, 0.f, 0.f, 0.f};
            const unsigned* b = (const unsigned*)bw;
            #pragma unroll
            for (int s = 0; s < GRU5_KS; s++) {
                unsigned a[4];
                a[0] = *(const unsigned*)&xs[g][s * 16 + 2 * tg];
                a[1] = *(const unsigned*)&xs[g + 8][s * 16 + 2 * tg];
                a[2] = *(const unsigned*)&xs[g][s * 16 + 2 * tg + 8];
                a[3] = *(const unsigned*)&xs[g + 8][s * 16 + 2 * tg + 8];
                gru5_mma(d, a, b[2 * s], b[2 * s + 1]);
            }
            int c = warp * 8 + 2 * tg;
            cs[g][c] = d[0]; cs[g][c + 1] = d[1]; cs[g + 8][c] = d[2]; cs[g + 8][c + 1] = d[3];
        }
        __syncthreads();
        {
            float hidden = to_float(from_float(cs[r][h]));
            float gate = to_float(from_float(cs[r][H + h]));
            float proj = to_float(from_float(cs[r][2 * H + h]));
            float st = to_float(ss[l][r][h]);
            float x = to_float(xs[r][h]);
            float z = sigmoid(gate);
            float h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
            float h_out = lerp(st, h_tilde, z);
            if (!aidx || aidx[m0 + r] >= 0) state[l * lstride + (long)srow * H + h] = from_float(h_out);
            float sg = sigmoid(proj);
            xs[r][h] = from_float(sg * h_out + (1.0f - sg) * x);
        }
        __syncthreads();
        if (l + 1 < L) { bw[0] = bn[0]; bw[1] = bn[1]; }
    }
    out[(long)(m0 + r) * H + h] = xs[r][h];
}
static void gru5_pack(unsigned* packed, const precision_t* const* W, int L, cudaStream_t st) {
    for (int l = 0; l < L; l++) gru5_pack_kernel<<<(GRU5_NT8 * 32 * GRU5_KS * 2 + 255) / 256, 256, 0, st>>>(packed, W[l], l);
}
static void gru5_launch(const precision_t* x, const unsigned* packed, precision_t* state, long lstride, precision_t* out, int B, int L, cudaStream_t st,
        const int* aidx = NULL, const float* aterm = NULL, const int* att = NULL, precision_t* ainit = NULL, long ainit_stride = 0, int ahz = 1, long aoff = 0) {
    assert(B % GRU5_RB == 0 && L == 4);
    gru5_kernel<4><<<B / GRU5_RB, 1024, 0, st>>>(x, (const uint4*)packed, state, lstride, out, aidx, aterm, att, ainit, ainit_stride, ahz, aoff);
}
