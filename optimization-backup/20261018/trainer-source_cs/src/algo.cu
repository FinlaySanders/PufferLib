#include <cublasLt.h>
#include "rec_fused.cuh"
#include "inventory_fused.cuh"
#include "entity_fused.cuh"
#include "entity_train_fused.cuh"
thread_local cublasLtHandle_t g_nh_epilogue_handle = NULL;
thread_local cublasLtHandle_t g_rec_lt = NULL;
static size_t nh_rec_workspace_bytes() {
    int mib=getenv("NH_REC_WS_MIB")?atoi(getenv("NH_REC_WS_MIB")):4;
    assert(mib>=4 && mib<=64);
    return (size_t)mib<<20;
}
// PufferNet model API + architecture
// Writing custom nets in 4.0+ requires a fair bit of code because you are
// responsible for defining your own activation and gradient buffers.
// You usually only ever need a custom Encoder.
typedef void (*init_weights_fn)(void* weights, ulong* seed, cudaStream_t stream);
typedef void (*reg_params_fn)(void* weights, Allocator* alloc);
typedef void (*reg_train_fn)(void* weights, void* buf, Allocator* acts, Allocator* grads, int B_TT);
typedef void (*reg_rollout_fn)(void* weights, void* buf, Allocator* alloc, int B);
typedef void* (*create_weights_fn)(void* self);
typedef Prec (*forward_fn)(void* weights, void* activations, Prec input, cudaStream_t stream);
typedef void (*encoder_backward_fn)(void* weights, void* activations,
    Prec grad, cudaStream_t stream);
typedef Prec (*decoder_backward_fn)(void* weights, void* activations,
    Float grad_logits, Float grad_logstd, Float grad_value, cudaStream_t stream);
typedef Prec (*network_forward_fn)(void* weights, Prec x,
    Prec state, void* activations, cudaStream_t stream);
typedef Prec (*network_forward_train_fn)(void* weights, Prec x,
    Prec state, Prec terminals, void* activations, int agent_off,
    cudaStream_t stream);
typedef Prec (*network_backward_fn)(void* weights,
    Prec grad, void* activations, cudaStream_t stream);

struct Encoder {
    forward_fn forward;
    encoder_backward_fn backward;
    init_weights_fn init_weights;
    reg_params_fn reg_params;
    reg_train_fn reg_train;
    reg_rollout_fn reg_rollout;
    create_weights_fn create_weights;
    int in_dim, out_dim;
    size_t activation_size;  // sizeof(EncoderActivations) or custom override
};

struct EncoderWeights {
    Prec weight;
    int in_dim, out_dim;
};

struct EncoderActivations {
    Prec out, saved_input, wgrad_scratch;
};

struct Decoder {
    forward_fn forward;
    decoder_backward_fn backward;
    init_weights_fn init_weights;
    reg_params_fn reg_params;
    reg_train_fn reg_train;
    reg_rollout_fn reg_rollout;
    create_weights_fn create_weights;
    int hidden_dim, output_dim;
    bool continuous;
    size_t activation_size;
};

struct DecoderWeights {
    Prec weight, logstd;
    int hidden_dim, output_dim;
    bool continuous;
};

struct DecoderActivations {
    Prec out, grad_out, saved_input, grad_input, wgrad_scratch, logstd_scratch;
};

struct Network {
    network_forward_fn forward;
    network_forward_train_fn forward_train;
    network_backward_fn backward;
    init_weights_fn init_weights;
    reg_params_fn reg_params;
    reg_train_fn reg_train;
    reg_rollout_fn reg_rollout;
    create_weights_fn create_weights;
    int hidden, num_layers, horizon;
};

// Side-stream dW (mm_tn) overlaps dX (mm_nn) on main during linear bwd.
thread_local cudaEvent_t g_main_ready = NULL;
thread_local cudaStream_t g_dw_stream = NULL;
thread_local cudaEvent_t g_dw_done = NULL;

// Concurrent streams need separate scratch buffers.
struct CublasStream {
    cudaStream_t stream;
    cublasHandle_t handle;
    void* workspace;
};
constexpr int CUBLAS_MAX_STREAMS = 8;
thread_local CublasStream g_cublas_streams[CUBLAS_MAX_STREAMS];
thread_local int g_num_cublas_streams = 0;

// Initialize on the calling thread before capturing any GEMMs on this stream.
void cublas_init_stream(cudaStream_t stream) {
    assert(g_num_cublas_streams < CUBLAS_MAX_STREAMS);
    const int ws_mib = getenv("PUF_CUBLAS_WS_MIB") ? atoi(getenv("PUF_CUBLAS_WS_MIB")) : 4;
    assert(ws_mib >= 4 && ws_mib <= 64);
    const size_t ws_bytes = (size_t)ws_mib << 20;

    CublasStream* cs = &g_cublas_streams[g_num_cublas_streams++];
    cs->stream = stream;
    cublasCreate(&cs->handle);
    size_t allocation_bytes = ws_bytes;
    if (getenv("NH_REC_LT") && nh_rec_workspace_bytes() > allocation_bytes)
        allocation_bytes = nh_rec_workspace_bytes();
    assert(cudaMalloc(&cs->workspace, allocation_bytes) == cudaSuccess);
    // Set the stream first: cublasSetStream resets the workspace.
    cublasSetStream(cs->handle, stream);
    cublasSetWorkspace(cs->handle, cs->workspace, ws_bytes);
    cublasSetMathMode(cs->handle, CUBLAS_DEFAULT_MATH);
}

static cublasHandle_t cublas_handle(cudaStream_t stream) {
    int i = 0;
    while (i < g_num_cublas_streams && g_cublas_streams[i].stream != stream) i++;
    assert(i < g_num_cublas_streams);
    return g_cublas_streams[i].handle;
}

void cublas_init_handle() {
    rec_fused_init();
    inventory_fused_init();
    entity_fused_init();
    entity_train_fused_init();
    if((getenv("NH_REC_LT") || getenv("NH_TRAIN_DW_LT")) && !g_rec_lt)
        assert(cublasLtCreate(&g_rec_lt)==CUBLAS_STATUS_SUCCESS);
    if (getenv("NH_FUSED_BR") && atoi(getenv("NH_FUSED_BR")) && !g_nh_epilogue_handle)
        assert(cublasLtCreate(&g_nh_epilogue_handle) == CUBLAS_STATUS_SUCCESS);
    // Evaluation creates another trainer on this thread with new streams.
    g_num_cublas_streams = 0;
    cublas_init_stream(0);
    cudaStreamCreateWithFlags(&g_dw_stream, cudaStreamNonBlocking);
    cublas_init_stream(g_dw_stream);
    cudaEventCreateWithFlags(&g_dw_done, cudaEventDisableTiming);
    cudaEventCreateWithFlags(&g_main_ready, cudaEventDisableTiming);
}

// Dense row-major GEMM: C = alpha * op_a(A) @ op_b(B) + beta * C
#include "rec_lt.cuh"
#include "train_dw_lt.cuh"
static void cublasGemmExDense(cublasOperation_t op_a, cublasOperation_t op_b,
        int M, int N, int K, void* A, void* B, void* C,
        cudaStream_t stream, float alpha = 1.0f, float beta = 0.0f) {
    if(rec_lt_try(op_a,op_b,M,N,K,A,B,C,stream,alpha,beta))return;
    if(train_dw_lt_try(op_a,op_b,M,N,K,A,B,C,stream,alpha,beta))return;
    int lda = (op_a == CUBLAS_OP_N) ? K : M;
    int ldb = (op_b == CUBLAS_OP_N) ? N : K;
    cublasGemmEx(cublas_handle(stream), op_b, op_a, N, M, K, &alpha,
        B, CUBLAS_PRECISION, ldb, A, CUBLAS_PRECISION, lda, &beta,
        C, CUBLAS_PRECISION, N, CUBLAS_COMPUTE, CUBLAS_GEMM_DEFAULT);
}

// out(...,N) = alpha * a(...,K) @ b(N,K)^T + beta * out: leading dims folded into M
void puf_mm(Prec* a, Prec* b, Prec* out, cudaStream_t stream,
        float alpha = 1.0f, float beta = 0.0f) {
    int M = batch_size(a->shape) * a->shape[ndim(a->shape)-2];
    int K = a->shape[ndim(a->shape)-1];
    int N = b->shape[ndim(b->shape)-2];
    cublasGemmExDense(CUBLAS_OP_N, CUBLAS_OP_T, M, N, K,
        a->data, b->data, out->data, stream, alpha, beta);
}

// out(M,N) = alpha * a(...,M)^T @ b(...,N) + beta * out: leading dims folded into K
void puf_mm_tn(Prec* a, Prec* b, Prec* out, cudaStream_t stream,
        float alpha = 1.0f, float beta = 0.0f) {
    int M = a->shape[ndim(a->shape)-1];
    int K = batch_size(a->shape) * a->shape[ndim(a->shape)-2];
    int N = b->shape[ndim(b->shape)-1];
    cublasGemmExDense(CUBLAS_OP_T, CUBLAS_OP_N, M, N, K,
        a->data, b->data, out->data, stream, alpha, beta);
}

// out(...,N) = alpha * a(...,K) @ b(K,N) + beta * out: leading dims folded into M
void puf_mm_nn(Prec* a, Prec* b, Prec* out, cudaStream_t stream,
        float alpha = 1.0f, float beta = 0.0f) {
    int M = batch_size(a->shape) * a->shape[ndim(a->shape)-2];
    int K = a->shape[ndim(a->shape)-1];
    int N = b->shape[ndim(b->shape)-1];
    cublasGemmExDense(CUBLAS_OP_N, CUBLAS_OP_N, M, N, K,
        a->data, b->data, out->data, stream, alpha, beta);
}

// Queue dW (mm_tn) on side stream once inputs are ready on main. Per-layer
// wgrad buffers are disjoint so multiple dWs can queue; puf_dw_join before muon.
void puf_mm_tn_async_after(Prec* a, Prec* b, Prec* out, cudaStream_t main_stream) {
    cudaEventRecord(g_main_ready, main_stream);
    cudaStreamWaitEvent(g_dw_stream, g_main_ready, 0);
    puf_mm_tn(a, b, out, g_dw_stream);
}

void puf_dw_join(cudaStream_t consumer) {
    cudaEventRecord(g_dw_done, g_dw_stream);
    cudaStreamWaitEvent(consumer, g_dw_done, 0);
}

// Weight init (needs cast, grid_size, numel/ndim from pufferl substrate).
__global__ void uniform_scale_kernel(float* data, float bound, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        data[idx] = data[idx] * 2.0f * bound - bound;
    }
}

// Uniform(-1/sqrt(fan_in), 1/sqrt(fan_in))
void puf_kaiming_init(Prec* dst,
        float gain, ulong seed, cudaStream_t stream) {
    assert(ndim(dst->shape) == 2);
    long rows = dst->shape[0], cols = dst->shape[1];
    assert(rows > 0 && cols > 0);
    long n = rows * cols;
    float bound = gain / sqrtf((float)cols);
    float* buf;
    cudaMalloc(&buf, n * sizeof(float));
    curandGenerator_t gen;
    curandCreateGenerator(&gen, CURAND_RNG_PSEUDO_DEFAULT);
    curandSetPseudoRandomGeneratorSeed(gen, seed);
    curandGenerateUniform(gen, buf, n);
    curandDestroyGenerator(gen);
    uniform_scale_kernel<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(buf, bound, n);
    cast<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(dst->data, buf, n);
    cudaFree(buf);
}

__device__ __forceinline__ float sigmoid(float x) {
    float z = expf(-fabsf(x));
    return x >= 0.0f ? 1.0f / (1.0f + z) : z / (1.0f + z);
}

__device__ __forceinline__ float lerp(float a, float b, float w) {
    float diff = b - a;
    return (fabsf(w) < 0.5f) ? a + w * diff : b - diff * (1.0f - w);
}

// Rollout MinGRU step: h = (1-z)*h + z*h_tilde, highway out = s*h + (1-s)*x.
__global__ void mingru_gate(precision_t* out, precision_t* next_state,
        const precision_t* combined, const precision_t* state_in,
        const precision_t* x_in, int H, int B) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    int N = B * H;
    if (idx >= N) {
        return;
    }

    int b = idx / H;
    int h = idx % H;

    int combined_base = b * 3 * H;
    float hidden = to_float(combined[combined_base + h]);
    float gate = to_float(combined[combined_base + H + h]);
    float proj = to_float(combined[combined_base + 2*H + h]);
    float state = to_float(state_in[idx]);
    float x = to_float(x_in[idx]);

    float z = sigmoid(gate);
    float h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
    float h_out = lerp(state, h_tilde, z);
    next_state[idx] = from_float(h_out);

    float s = sigmoid(proj);
    out[idx] = from_float(s * h_out + (1.0f - s) * x);
}

// Train scan buffers. Cache post-reset h inputs; recompute outputs in bwd.
struct PrefixScan {
    precision_t* combined_ptr = NULL;
    precision_t* state_ptr = NULL;
    precision_t* input_ptr = NULL;  // (B, T, H) pre-projection input (highway)
    precision_t* terminals_ptr = NULL;  // (B, T), reset before step t if terminal[t]
    int B = 0, T = 0, H = 0;
    Prec scan_h;  // (B, T, H), recurrent input to each step
    Prec out, next_state;
    Prec grad_combined, grad_state;
    Prec grad_input;
};

// Train scan: match rollout's precision_t recurrent state between steps.
__global__ void mingru_scan_forward(PrefixScan scan) {
    int T_seq = scan.T, H = scan.H, B = scan.B;
    precision_t* __restrict__ out = scan.out.data;
    precision_t* __restrict__ next_state = scan.next_state.data;
    precision_t* __restrict__ scan_h = scan.scan_h.data;
    const precision_t* __restrict__ combined = scan.combined_ptr;
    const precision_t* __restrict__ state = scan.state_ptr;
    const precision_t* __restrict__ input = scan.input_ptr;
    const precision_t* __restrict__ terminals = scan.terminals_ptr;

    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= B * H) {
        return;
    }

    int b = idx / H;
    int h = idx % H;

    int bH = b * H;
    int H3 = 3 * H;
    int H2 = 2 * H;
    int bHT = bH * T_seq;
    const int out_base = bHT + h;
    int cbase = 3 * bHT;

    // h_0
    float h_t = to_float(state[bH + h]);
    int h_base = b * T_seq * H + h;

    const precision_t* __restrict__ combined_h_base = &combined[cbase + h];
    const precision_t* __restrict__ combined_g_base = &combined[cbase + H + h];
    const precision_t* __restrict__ combined_p_base = &combined[cbase + H2 + h];

    int out_curr = out_base;
    int t_offset = 0;

    for (int t = 0; t < T_seq; t++) {
        // terminal[t] and observation[t] are emitted together after the prior step.
        if (terminals != NULL && to_float(terminals[b * T_seq + t]) != 0.0f) {
            h_t = 0.0f;
        }
        scan_h[h_base + t * H] = from_float(h_t);

        float hidden_val = to_float(__ldg(&combined_h_base[t_offset]));
        float gate_val = to_float(__ldg(&combined_g_base[t_offset]));
        float proj_val = to_float(__ldg(&combined_p_base[t_offset]));
        float x_val = to_float(__ldg(&input[out_base + t * H]));

        // h = (1-z)*h + z*h_tilde  (exact sigmoid; matches prior train log-space)
        float z = sigmoid(gate_val);
        float h_tilde = (hidden_val >= 0.0f) ? hidden_val + 0.5f : sigmoid(hidden_val);
        h_t = lerp(h_t, h_tilde, z);

        float proj_sigmoid = sigmoid(proj_val);
        out[out_curr] = from_float(proj_sigmoid * h_t + (1.0f - proj_sigmoid) * x_val);
        h_t = to_float(from_float(h_t));

        out_curr += H;
        t_offset += H3;
    }

    next_state[bH + h] = from_float(h_t);
}

// Linear reverse scan. Cache is bf16 h only; a,z,h_tilde recomputed from gates in f32.
__global__ void mingru_scan_backward(PrefixScan scan,
        const precision_t* __restrict__ grad_out,
        const precision_t* __restrict__ grad_next_state) {
    int T_seq = scan.T, H = scan.H, B = scan.B;
    precision_t* __restrict__ grad_combined = scan.grad_combined.data;
    precision_t* __restrict__ grad_state = scan.grad_state.data;
    precision_t* __restrict__ grad_input = scan.grad_input.data;
    const precision_t* __restrict__ combined = scan.combined_ptr;
    const precision_t* __restrict__ input = scan.input_ptr;
    const precision_t* __restrict__ terminals = scan.terminals_ptr;
    const precision_t* __restrict__ scan_h = scan.scan_h.data;

    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= B * H) {
        return;
    }

    int b = idx / H;
    int h = idx % H;

    int bHT = b * H * T_seq;
    int cbase = 3 * bHT;
    int H3 = 3 * H;
    int H2 = 2 * H;
    const int state_idx = b * H + h;
    const int out_base = bHT + h;
    const int h_base = b * T_seq * H + h;

    const precision_t* __restrict__ combined_h_base = &combined[cbase + h];
    const precision_t* __restrict__ combined_g_base = &combined[cbase + H + h];
    const precision_t* __restrict__ combined_p_base = &combined[cbase + H2 + h];

    precision_t* __restrict__ grad_combined_h_base = &grad_combined[cbase + h];
    precision_t* __restrict__ grad_combined_g_base = &grad_combined[cbase + H + h];
    precision_t* __restrict__ grad_combined_p_base = &grad_combined[cbase + H2 + h];

    // dh flowing into h_t from the future (and grad_next at t=T).
    float dh = to_float(grad_next_state[state_idx]);

    for (int t = T_seq; t >= 1; --t) {
        int t0 = t - 1;  // 0-based step
        int t_offset = t0 * H3;
        int input_idx = out_base + t0 * H;

        float h_prev = to_float(__ldg(&scan_h[h_base + (t - 1) * H]));

        float hidden_val = to_float(__ldg(&combined_h_base[t_offset]));
        float gate_val = to_float(__ldg(&combined_g_base[t_offset]));
        float proj_val = to_float(__ldg(&combined_p_base[t_offset]));
        float x_val = to_float(__ldg(&input[input_idx]));
        float grad_out_val = to_float(__ldg(&grad_out[input_idx]));

        float z = sigmoid(gate_val);
        float h_tilde = (hidden_val >= 0.0f) ? hidden_val + 0.5f : sigmoid(hidden_val);
        float h_t = lerp(h_prev, h_tilde, z);
        float proj_sigmoid = sigmoid(proj_val);

        // highway: out = s*h + (1-s)*x
        float dh_from_out = grad_out_val * proj_sigmoid;
        float grad_proj = grad_out_val * (h_t - x_val) * proj_sigmoid * (1.0f - proj_sigmoid);
        grad_input[input_idx] = from_float(grad_out_val * (1.0f - proj_sigmoid));
        grad_combined_p_base[t_offset] = from_float(grad_proj);

        float dh_total = dh + dh_from_out;

        // h = (1-z)*h_prev + z*h_tilde
        float d_h_prev = dh_total * (1.0f - z);
        float d_h_tilde = dh_total * z;
        float d_z = dh_total * (h_tilde - h_prev);

        // z = sigmoid(gate)
        float d_gate = d_z * z * (1.0f - z);
        // h_tilde = hidden+0.5  or  sigmoid(hidden)
        float d_hidden = (hidden_val >= 0.0f)
            ? d_h_tilde
            : d_h_tilde * h_tilde * (1.0f - h_tilde);

        grad_combined_h_base[t_offset] = from_float(d_hidden);
        grad_combined_g_base[t_offset] = from_float(d_gate);

        // terminal before this step zeroed h_prev contribution into this step;
        // after bwd through the step, cut gradient flow into pre-reset state.
        dh = d_h_prev;
        if (terminals != NULL &&
                to_float(terminals[b * T_seq + t0]) != 0.0f) {
            dh = 0.0f;
        }
    }

    grad_state[state_idx] = from_float(dh);
}


// Preload independent gates into registers, then apply the original ordered
// recurrence. No time-parallel approximation or additional activation storage.
template<int TILE>
__global__ void mingru_scan_forward_regs(PrefixScan scan) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    int H = scan.H, T = scan.T;
    if (idx >= scan.B * H) return;
    int b = idx / H, h = idx % H;
    int base = b * H * T, cbase = 3 * base;
    float carry = to_float(scan.state_ptr[idx]);
    for (int begin = 0; begin < T; begin += TILE) {
        float zs[TILE], hs[TILE], ps[TILE], xs[TILE];
        bool ends[TILE];
        #pragma unroll
        for (int j = 0; j < TILE; j++) {
            int t = begin + j;
            if (t < T) {
                int off = cbase + 3 * H * t + h;
                float hidden = to_float(__ldg(scan.combined_ptr + off));
                float gate = to_float(__ldg(scan.combined_ptr + off + H));
                float proj = to_float(__ldg(scan.combined_ptr + off + 2 * H));
                zs[j] = sigmoid(gate);
                hs[j] = hidden >= 0.0f ? hidden + 0.5f : sigmoid(hidden);
                ps[j] = sigmoid(proj);
                xs[j] = to_float(__ldg(scan.input_ptr + base + t * H + h));
                ends[j] = scan.terminals_ptr != NULL &&
                    to_float(scan.terminals_ptr[b * T + t]) != 0.0f;
            }
        }
        #pragma unroll
        for (int j = 0; j < TILE; j++) {
            int t = begin + j;
            if (t < T) {
                if (ends[j]) carry = 0.0f;
                int off = base + t * H + h;
                scan.scan_h.data[off] = from_float(carry);
                carry = lerp(carry, hs[j], zs[j]);
                scan.out.data[off] = from_float(ps[j] * carry + (1.0f - ps[j]) * xs[j]);
                carry = to_float(from_float(carry));
            }
        }
    }
    scan.next_state.data[idx] = from_float(carry);
}

template<int TILE>
__global__ void mingru_scan_backward_regs(PrefixScan scan,
        const precision_t* __restrict__ grad_out,
        const precision_t* __restrict__ grad_next_state) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    int H = scan.H, T = scan.T;
    if (idx >= scan.B * H) return;
    int b = idx / H, h = idx % H;
    int base = b * H * T, cbase = 3 * base;
    float dh = to_float(grad_next_state[idx]);
    for (int end = T; end > 0; end -= TILE) {
        float zs[TILE], hs[TILE], hps[TILE], outs[TILE];
        bool positive[TILE], ends[TILE];
        #pragma unroll
        for (int j = 0; j < TILE; j++) {
            int t = end - 1 - j;
            if (t >= 0) {
                int off = cbase + 3 * H * t + h;
                int row = base + t * H + h;
                float hidden = to_float(__ldg(scan.combined_ptr + off));
                float gate = to_float(__ldg(scan.combined_ptr + off + H));
                float proj = to_float(__ldg(scan.combined_ptr + off + 2 * H));
                float x = to_float(__ldg(scan.input_ptr + row));
                float gout = to_float(__ldg(grad_out + row));
                float hp = to_float(__ldg(scan.scan_h.data + row));
                float z = sigmoid(gate);
                float ht = hidden >= 0.0f ? hidden + 0.5f : sigmoid(hidden);
                float ps = sigmoid(proj);
                float h_t = lerp(hp, ht, z);
                scan.grad_input.data[row] = from_float(gout * (1.0f - ps));
                scan.grad_combined.data[off + 2 * H] =
                    from_float(gout * (h_t - x) * ps * (1.0f - ps));
                zs[j] = z;
                hs[j] = ht;
                hps[j] = hp;
                outs[j] = gout * ps;
                positive[j] = hidden >= 0.0f;
                ends[j] = scan.terminals_ptr != NULL &&
                    to_float(scan.terminals_ptr[b * T + t]) != 0.0f;
            }
        }
        #pragma unroll
        for (int j = 0; j < TILE; j++) {
            int t = end - 1 - j;
            if (t >= 0) {
                int off = cbase + 3 * H * t + h;
                float z = zs[j], ht = hs[j];
                float total = dh + outs[j];
                float dht = total * z;
                float dz = total * (ht - hps[j]);
                scan.grad_combined.data[off] = from_float(
                    positive[j] ? dht : dht * ht * (1.0f - ht));
                scan.grad_combined.data[off + H] = from_float(dz * z * (1.0f - z));
                dh = total * (1.0f - z);
                if (ends[j]) dh = 0.0f;
            }
        }
    }
    scan.grad_state.data[idx] = from_float(dh);
}

// Coalesced T-tile load + sequential apply. 32 h-threads apply after the load.
// Use when T is long and seq occupancy B*H is not already huge.
#define MINGRU_TILE 32

template<int TILE>
__global__ void mingru_scan_forward_row(PrefixScan scan) {
    int T_seq = scan.T, H = scan.H;
    int hx = threadIdx.x, t_local = threadIdx.y;
    int h = blockIdx.y * 32 + hx;
    int h_ok = h < H;
    int b = blockIdx.x, H3 = 3 * H, bHT = b * H * T_seq, cbase = 3 * bHT;
    float h_t = h_ok ? to_float(scan.state_ptr[b * H + h]) : 0.0f;
    __shared__ float sm_z[TILE][32];
    __shared__ float sm_ht[TILE][32];
    __shared__ float sm_s[TILE][32];
    __shared__ float sm_x[TILE][32];
    __shared__ float sm_term[TILE][32];
    for (int c = 0; c < (T_seq + TILE - 1) / TILE; c++) {
        int t = c * TILE + t_local;
        float z = 0.0f, h_tilde = 0.0f, s = 0.0f, x = 0.0f, term = 0.0f;
        if (t < T_seq && h_ok) {
            int off = t * H3 + h;
            float hidden = to_float(scan.combined_ptr[cbase + off]);
            float gate = to_float(scan.combined_ptr[cbase + H + off]);
            float proj = to_float(scan.combined_ptr[cbase + 2 * H + off]);
            x = to_float(scan.input_ptr[bHT + t * H + h]);
            z = sigmoid(gate);
            h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
            s = sigmoid(proj);
            term = scan.terminals_ptr != NULL &&
                to_float(scan.terminals_ptr[b * T_seq + t]) != 0.0f;
        }
        sm_z[t_local][hx] = z;
        sm_ht[t_local][hx] = h_tilde;
        sm_s[t_local][hx] = s;
        sm_x[t_local][hx] = x;
        sm_term[t_local][hx] = term;
        __syncthreads();
        if (t_local == 0 && h_ok) {
            int nloc = min(TILE, T_seq - c * TILE);
            for (int i = 0; i < nloc; i++) {
                if (sm_term[i][hx] != 0.0f) {
                    h_t = 0.0f;
                }
                int tt = c * TILE + i;
                scan.scan_h.data[bHT + tt * H + h] = from_float(h_t);
                h_t = lerp(h_t, sm_ht[i][hx], sm_z[i][hx]);
                float sv = sm_s[i][hx];
                scan.out.data[bHT + tt * H + h] =
                    from_float(sv * h_t + (1.0f - sv) * sm_x[i][hx]);
                h_t = to_float(from_float(h_t));
            }
        }
        __syncthreads();
    }
    if (t_local == 0 && h_ok) {
        scan.next_state.data[b * H + h] = from_float(h_t);
    }
}

template<int TILE>
__global__ void mingru_scan_backward_row(PrefixScan scan,
        const precision_t* __restrict__ grad_out,
        const precision_t* __restrict__ grad_next_state) {
    int T_seq = scan.T, H = scan.H;
    int hx = threadIdx.x, t_local = threadIdx.y;
    int h = blockIdx.y * 32 + hx;
    int h_ok = h < H;
    int b = blockIdx.x, H3 = 3 * H, bHT = b * H * T_seq, cbase = 3 * bHT;
    float dh = h_ok ? to_float(grad_next_state[b * H + h]) : 0.0f;
    __shared__ float sm_z[TILE][32];
    __shared__ float sm_ht[TILE][32];
    __shared__ float sm_s[TILE][32];
    __shared__ float sm_x[TILE][32];
    __shared__ float sm_hp[TILE][32];
    __shared__ float sm_go[TILE][32];
    __shared__ float sm_hid[TILE][32];
    __shared__ float sm_term[TILE][32];
    for (int c = (T_seq + TILE - 1) / TILE - 1; c >= 0; c--) {
        int t = c * TILE + t_local;
        float z = 0.0f, h_tilde = 0.0f, s = 0.0f, x = 0.0f;
        float h_prev = 0.0f, gout = 0.0f, hidden = 0.0f, term = 0.0f;
        if (t < T_seq && h_ok) {
            int off = t * H3 + h;
            hidden = to_float(scan.combined_ptr[cbase + off]);
            float gate = to_float(scan.combined_ptr[cbase + H + off]);
            float proj = to_float(scan.combined_ptr[cbase + 2 * H + off]);
            x = to_float(scan.input_ptr[bHT + t * H + h]);
            h_prev = to_float(scan.scan_h.data[bHT + t * H + h]);
            gout = to_float(grad_out[bHT + t * H + h]);
            z = sigmoid(gate);
            h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
            s = sigmoid(proj);
            term = scan.terminals_ptr != NULL &&
                to_float(scan.terminals_ptr[b * T_seq + t]) != 0.0f;
        }
        sm_z[t_local][hx] = z;
        sm_ht[t_local][hx] = h_tilde;
        sm_s[t_local][hx] = s;
        sm_x[t_local][hx] = x;
        sm_hp[t_local][hx] = h_prev;
        sm_go[t_local][hx] = gout;
        sm_hid[t_local][hx] = hidden;
        sm_term[t_local][hx] = term;
        __syncthreads();
        if (t_local == 0 && h_ok) {
            for (int i = min(TILE, T_seq - c * TILE) - 1; i >= 0; i--) {
                int tt = c * TILE + i;
                z = sm_z[i][hx];
                s = sm_s[i][hx];
                gout = sm_go[i][hx];
                h_tilde = sm_ht[i][hx];
                h_prev = sm_hp[i][hx];
                float h_t = lerp(h_prev, h_tilde, z);
                float dh_total = dh + gout * s;
                float d_h_tilde = dh_total * z;
                int off = tt * H3 + h;
                scan.grad_input.data[bHT + tt * H + h] =
                    from_float(gout * (1.0f - s));
                scan.grad_combined.data[cbase + off] = from_float(
                    sm_hid[i][hx] >= 0.0f ? d_h_tilde
                    : d_h_tilde * h_tilde * (1.0f - h_tilde));
                scan.grad_combined.data[cbase + H + off] =
                    from_float(dh_total * (h_tilde - h_prev) * z * (1.0f - z));
                scan.grad_combined.data[cbase + 2 * H + off] =
                    from_float(gout * (h_t - sm_x[i][hx]) * s * (1.0f - s));
                dh = sm_term[i][hx] != 0.0f ? 0.0f : dh_total * (1.0f - z);
            }
        }
        __syncthreads();
    }
    if (t_local == 0 && h_ok) {
        scan.grad_state.data[b * H + h] = from_float(dh);
    }
}

__global__ void sum_rows_to_precision_kernel(precision_t* __restrict__ dst,
        const float* __restrict__ src, int R, int C) {
    int col = blockIdx.x * blockDim.x + threadIdx.x;
    if (col >= C) {
        return;
    }
    float sum = 0.0f;
    for (int r = 0; r < R; r++) {
        sum += src[r * C + col];
    }
    dst[col] = from_float(sum);
}

__global__ void assemble_decoder_grad(
        precision_t* __restrict__ dst, const float* __restrict__ grad_logits,
        const float* __restrict__ grad_value, int B_TT, int od, int od_plus_1) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= B_TT * od_plus_1) {
        return;
    }
    int row = idx / od_plus_1, col = idx % od_plus_1;
    dst[idx] = from_float((col < od) ? grad_logits[row * od + col] : grad_value[row]);
}

Prec encoder_forward(void* w, void* activations, Prec input, cudaStream_t stream) {
    EncoderWeights* ew = (EncoderWeights*)w;
    EncoderActivations* a = (EncoderActivations*)activations;
    // Train acts register saved_input; rollout acts leave it null.
    if (a->saved_input.data) {
        puf_copy(&a->saved_input, &input, stream);
    }
    puf_mm(&input, &ew->weight, &a->out, stream);
    return a->out;
}

void encoder_backward(void* w, void* activations, Prec grad, cudaStream_t stream) {
    EncoderActivations* a = (EncoderActivations*)activations;
    // Last layer before join: nothing left on main to overlap, so sync dW.
    puf_mm_tn(&grad, &a->saved_input, &a->wgrad_scratch, stream);
}

void encoder_init_weights(void* w, ulong* seed, cudaStream_t stream) {
    EncoderWeights* ew = (EncoderWeights*)w;
    Prec wt = {
        .data = ew->weight.data,
        .shape = {ew->out_dim, ew->in_dim},
    };
    puf_kaiming_init(&wt, sqrtf(2.0f), (*seed)++, stream);
}

void encoder_reg_params(void* w, Allocator* alloc) {
    EncoderWeights* ew = (EncoderWeights*)w;
    ew->weight = {.shape = {ew->out_dim, ew->in_dim}};
    alloc_register(alloc, &ew->weight);
}

void encoder_reg_train(void* w, void* activations,
        Allocator* acts, Allocator* grads, int B_TT) {
    EncoderWeights* ew = (EncoderWeights*)w;
    EncoderActivations* a = (EncoderActivations*)activations;
    *a = (EncoderActivations){
        .out =              {.shape = {B_TT, ew->out_dim}},
        .saved_input =      {.shape = {B_TT, ew->in_dim}},
        .wgrad_scratch =    {.shape = {ew->out_dim, ew->in_dim}},
    };
    alloc_register(acts, &a->out);
    alloc_register(acts, &a->saved_input);
    alloc_register(grads, &a->wgrad_scratch);
}

void encoder_reg_rollout(void* w, void* activations, Allocator* alloc, int B) {
    EncoderWeights* ew = (EncoderWeights*)w;
    EncoderActivations* a = (EncoderActivations*)activations;
    a->out = {.shape = {B, ew->out_dim}};
    alloc_register(alloc, &a->out);
}

void* encoder_create_weights(void* self) {
    Encoder* e = (Encoder*)self;
    EncoderWeights* ew = (EncoderWeights*)calloc(1, sizeof(EncoderWeights));
    ew->in_dim = e->in_dim; ew->out_dim = e->out_dim;
    return ew;
}

// ===== Stage B2/B3 (14 Oct 2026): tensor-core GEMM for inference rows (NH_GEMM_FUSED=1) =====
// out[m,n] = relu?(sum_k A[m,k] W[n,k] + bias[n]); bf16 operands, fp32 accumulate on tensor cores (wmma 16x16x16), 64x64 block tiles,
// one launch per matmul; blocks whose first row is a padded scheduler row exit at once. Same operand convention as puf_mm.
#include <mma.h>
thread_local const int* g_row_valid = NULL; thread_local int g_row_valid_rows = 0; thread_local bool g_small_gemm_infer = false;
static int nh_gemm_fused_env() { static int v = -1; if (v < 0) v = getenv("NH_GEMM_FUSED") ? atoi(getenv("NH_GEMM_FUSED")) : 0; return v; }
#define WG_BM 64
#define WG_BN 64
#define WG_BK 32
__global__ void __launch_bounds__(256) wmma_gemm_kernel(const __nv_bfloat16* __restrict__ A, const __nv_bfloat16* __restrict__ W,
        __nv_bfloat16* __restrict__ O, const __nv_bfloat16* __restrict__ bias, int relu, int M, int N, int K, const int* __restrict__ row_valid) {
    using namespace nvcuda;
    int m0 = blockIdx.x * WG_BM, n0 = blockIdx.y * WG_BN;
    if (row_valid && row_valid[m0] < 0) return;
    __shared__ __align__(32) __nv_bfloat16 As[WG_BM][WG_BK];
    __shared__ __align__(32) __nv_bfloat16 Ws[WG_BN][WG_BK];
    __shared__ __align__(32) float Cs[WG_BM][WG_BN];
    int t = threadIdx.x, warp = t >> 5, wm = warp >> 1, wn = warp & 1;
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc[2];
    wmma::fill_fragment(acc[0], 0.f); wmma::fill_fragment(acc[1], 0.f);
    const bool vec8 = (K % 8) == 0;
    for (int k0 = 0; k0 < K; k0 += WG_BK) {
        if (vec8) { /* 8 bf16 per thread per tile */
            { int r = t >> 2, k = (t & 3) * 8; int gm = m0 + r, gk = k0 + k;
              uint4 v = (gm < M && gk < K) ? *(const uint4*)(A + (long)gm * K + gk) : make_uint4(0, 0, 0, 0); *(uint4*)&As[r][k] = v; }
            { int c = t >> 2, k = (t & 3) * 8; int gn = n0 + c, gk = k0 + k;
              uint4 v = (gn < N && gk < K) ? *(const uint4*)(W + (long)gn * K + gk) : make_uint4(0, 0, 0, 0); *(uint4*)&Ws[c][k] = v; }
        } else {
            for (int i = t; i < WG_BM * WG_BK; i += 256) { int r = i / WG_BK, k = i % WG_BK; int gm = m0 + r, gk = k0 + k;
                As[r][k] = (gm < M && gk < K) ? A[(long)gm * K + gk] : __float2bfloat16(0.f); }
            for (int i = t; i < WG_BN * WG_BK; i += 256) { int c = i / WG_BK, k = i % WG_BK; int gn = n0 + c, gk = k0 + k;
                Ws[c][k] = (gn < N && gk < K) ? W[(long)gn * K + gk] : __float2bfloat16(0.f); }
        }
        __syncthreads();
        #pragma unroll
        for (int kk = 0; kk < WG_BK; kk += 16) {
            wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::row_major> fa;
            wmma::load_matrix_sync(fa, &As[wm * 16][kk], WG_BK);
            #pragma unroll
            for (int j = 0; j < 2; j++) {
                wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::col_major> fb;
                wmma::load_matrix_sync(fb, &Ws[wn * 32 + j * 16][kk], WG_BK);
                wmma::mma_sync(acc[j], fa, fb, acc[j]);
            }
        }
        __syncthreads();
    }
    wmma::store_matrix_sync(&Cs[wm * 16][wn * 32], acc[0], WG_BN, wmma::mem_row_major);
    wmma::store_matrix_sync(&Cs[wm * 16][wn * 32 + 16], acc[1], WG_BN, wmma::mem_row_major);
    __syncthreads();
    for (int i = t; i < WG_BM * WG_BN; i += 256) {
        int r = i / WG_BN, c = i % WG_BN; int gm = m0 + r, gn = n0 + c;
        if (gm >= M || gn >= N) continue;
        float v = Cs[r][c] + (bias ? __bfloat162float(bias[gn]) : 0.f);
        if (relu) v = fmaxf(v, 0.f);
        O[(long)gm * N + gn] = __float2bfloat16(v);
    }
}
static bool nh_small_mm_raw(const precision_t* A, const precision_t* W, precision_t* O, const precision_t* bias, int relu, int M, int N, int K, cudaStream_t stream) {
    if (!nh_gemm_fused_env() || !g_small_gemm_infer || M <= 0 || N <= 0 || K <= 0) return false;
    const int* rv = (g_row_valid && M == g_row_valid_rows) ? g_row_valid : NULL;
    dim3 grid((M + WG_BM - 1) / WG_BM, (N + WG_BN - 1) / WG_BN);
    wmma_gemm_kernel<<<grid, 256, 0, stream>>>((const __nv_bfloat16*)A, (const __nv_bfloat16*)W, (__nv_bfloat16*)O, (const __nv_bfloat16*)bias, relu, M, N, K, rv);
    return true;
}
// Same operand convention as puf_mm: out(M,N) = a(M,K) @ b(N,K)^T (+ bias[N]) (relu)
static bool nh_small_mm(Prec* a, Prec* b, Prec* out, const precision_t* bias, int relu, cudaStream_t stream) {
    int M = batch_size(a->shape) * a->shape[ndim(a->shape)-2];
    int K = a->shape[ndim(a->shape)-1];
    int N = b->shape[ndim(b->shape)-2];
    return nh_small_mm_raw(a->data, b->data, out->data, bias, relu, M, N, K, stream);
}
Prec decoder_forward(void* w, void* activations, Prec input, cudaStream_t stream) {
    DecoderWeights* dw = (DecoderWeights*)w;
    DecoderActivations* a = (DecoderActivations*)activations;
    if (a->saved_input.data) {
        puf_copy(&a->saved_input, &input, stream);
    }
    if (!a->saved_input.data && nh_small_mm(&input, &dw->weight, &a->out, NULL, 0, stream)) return a->out;
    puf_mm(&input, &dw->weight, &a->out, stream);
    return a->out;
}

void decoder_init_weights(void* w, ulong* seed, cudaStream_t stream) {
    DecoderWeights* dw = (DecoderWeights*)w;
    Prec wt = {
        .data = dw->weight.data,
        .shape = {dw->output_dim + 1, dw->hidden_dim},
    };
    puf_kaiming_init(&wt, 1.0f, (*seed)++, stream);
}

void decoder_reg_params(void* w, Allocator* alloc) {
    DecoderWeights* dw = (DecoderWeights*)w;
    dw->weight = {.shape = {dw->output_dim + 1, dw->hidden_dim}};
    alloc_register(alloc, &dw->weight);
    if (dw->continuous) {
        dw->logstd = {.shape = {1, dw->output_dim}};
        alloc_register(alloc,&dw->logstd);
    }
}

void decoder_reg_train(void* w, void* activations,
        Allocator* acts, Allocator* grads, int B_TT) {
    DecoderWeights* dw = (DecoderWeights*)w;
    DecoderActivations* a = (DecoderActivations*)activations;
    int od1 = dw->output_dim + 1;
    *a = (DecoderActivations){
        .out =              {.shape = {B_TT, od1}},
        .grad_out =         {.shape = {B_TT, od1}},
        .saved_input =      {.shape = {B_TT, dw->hidden_dim}},
        .grad_input =       {.shape = {B_TT, dw->hidden_dim}},
        .wgrad_scratch =    {.shape = {od1, dw->hidden_dim}},
        .logstd_scratch =   {.shape = {1, dw->output_dim}},
    };
    alloc_register(acts, &a->out);
    alloc_register(acts, &a->saved_input);
    alloc_register(acts, &a->grad_out);
    alloc_register(acts, &a->grad_input);
    alloc_register(grads, &a->wgrad_scratch);
    if (dw->continuous) {
        alloc_register(grads, &a->logstd_scratch);
    }
}

void decoder_reg_rollout(void* w, void* activations, Allocator* alloc, int B) {
    DecoderWeights* dw = (DecoderWeights*)w;
    DecoderActivations* a = (DecoderActivations*)activations;
    a->out = {.shape = {B, dw->output_dim + 1}};
    alloc_register(alloc, &a->out);
}

void* decoder_create_weights(void* self) {
    Decoder* d = (Decoder*)self;
    DecoderWeights* dw = (DecoderWeights*)calloc(1, sizeof(DecoderWeights));
    dw->hidden_dim = d->hidden_dim;
    dw->output_dim = d->output_dim;
    dw->continuous = d->continuous;
    return dw;
}

Prec decoder_backward(void* w, void* activations, Float grad_logits,
        Float grad_logstd, Float grad_value, cudaStream_t stream) {
    DecoderWeights* dw = (DecoderWeights*)w;
    DecoderActivations* a = (DecoderActivations*)activations;
    int B_TT = a->saved_input.shape[0];
    int od = dw->output_dim, od1 = od + 1;
    assemble_decoder_grad<<<grid_size(B_TT * od1), BLOCK_SIZE, 0, stream>>>(
        a->grad_out.data, grad_logits.data, grad_value.data, B_TT, od, od1);
    // dW // dX: weight grad on side stream, dX on main (needed for residual chain).
    puf_mm_tn_async_after(&a->grad_out, &a->saved_input, &a->wgrad_scratch, stream);
    if (dw->continuous && grad_logstd.data != NULL) {
        sum_rows_to_precision_kernel<<<grid_size(dw->output_dim), BLOCK_SIZE, 0, stream>>>(
            a->logstd_scratch.data, grad_logstd.data, B_TT, dw->output_dim);
    }
    puf_mm_nn(&a->grad_out, &dw->weight, &a->grad_input, stream);
    return a->grad_input;
}

struct MinGRUActivations {
    // Rollout
    Prec* combined;       // (B rollout, 3*T)[num_layers]
    Prec out;             // (B rollout, T)
    Prec next_state;      // (B rollout, T)
    // Training
    Prec* saved_inputs;   // (B, TT, T)[num_layers]
    PrefixScan* scan_bufs;           // [num_layers]
    Prec* combined_bufs;  // (B*TT, 3*T)[num_layers]
    Prec* wgrad_scratch;  // (3*T, T)[num_layers]
    Prec grad_input_buf;  // (B*TT, T)
    Prec grad_next_state; // (B, 1, T)
};

struct MinGRUWeights {
    int hidden, num_layers, horizon;
    Prec* weights;  // [num_layers]
};

Prec mingru_state_layer(Prec& state, int layer, int agent_off, int B) {
    long A = state.shape[1], H = state.shape[2];
    return {
        .data = state.data + ((long)layer * A + agent_off) * H,
        .shape = {B, H},
    };
}

void mingru_init_weights(void* w, ulong* seed, cudaStream_t stream) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    for (int i = 0; i < m->num_layers; i++) {
        Prec w2d = {
            .data = m->weights[i].data,
            .shape = {3 * m->hidden, m->hidden},
        };
        puf_kaiming_init(&w2d, 1.0f, (*seed)++, stream);
    }
}

void mingru_reg_params(void* w, Allocator* alloc) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    for (int i = 0; i < m->num_layers; i++) {
        m->weights[i] = {.shape = {3 * m->hidden, m->hidden}};
        alloc_register(alloc, &m->weights[i]);
    }
}

void mingru_reg_train(void* w, void* activations,
        Allocator* acts, Allocator* grads, int B_TT) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int H = m->hidden, TT = m->horizon, B = B_TT / TT;
    a->saved_inputs = (Prec*)calloc(m->num_layers, sizeof(Prec));
    a->scan_bufs = (PrefixScan*)calloc(m->num_layers, sizeof(PrefixScan));
    a->combined_bufs = (Prec*)calloc(m->num_layers, sizeof(Prec));
    a->wgrad_scratch = (Prec*)calloc(m->num_layers, sizeof(Prec));
    a->grad_input_buf = {.shape = {B_TT, H}};
    a->grad_next_state = {.shape = {B, 1, H}};
    alloc_register(acts, &a->grad_input_buf);
    alloc_register(acts, &a->grad_next_state);
    for (int i = 0; i < m->num_layers; i++) {
        a->scan_bufs[i] = {
            .B = B, .T = TT, .H = H,
            .scan_h =           {.shape = {B, TT, H}},
            .out =              {.shape = {B, TT, H}},
            .next_state =       {.shape = {B, 1, H}},
            .grad_combined =    {.shape = {B, TT, 3 * H}},
            .grad_state =       {.shape = {B, 1, H}},
            .grad_input =       {.shape = {B, TT, H}},
        };
        a->saved_inputs[i]  = {.shape = {B, TT, H}};
        a->combined_bufs[i] = {.shape = {B_TT, 3 * H}};
        a->wgrad_scratch[i] = {.shape = {3 * H, H}};
        alloc_register(acts, &a->saved_inputs[i]);
        alloc_register(acts, &a->combined_bufs[i]);
        alloc_register(acts, &a->scan_bufs[i].out);
        alloc_register(acts, &a->scan_bufs[i].next_state);
        alloc_register(acts, &a->scan_bufs[i].scan_h);
        alloc_register(acts, &a->scan_bufs[i].grad_combined);
        alloc_register(acts, &a->scan_bufs[i].grad_state);
        alloc_register(acts, &a->scan_bufs[i].grad_input);
        alloc_register(grads, &a->wgrad_scratch[i]);
    }
}

void mingru_reg_rollout(void* weights, void* activations,
        Allocator* alloc, int B_inf) {
    MinGRUWeights* w = (MinGRUWeights*)weights;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int H = w->hidden;
    a->combined = (Prec*)calloc(w->num_layers, sizeof(Prec));
    for (int i = 0; i < w->num_layers; i++) {
        a->combined[i] = {.shape = {B_inf, 3 * H}};
        alloc_register(alloc, &a->combined[i]);
    }
    a->out = {.shape = {B_inf, H}};
    a->next_state = {.shape = {B_inf, H}};
    alloc_register(alloc, &a->out);
    alloc_register(alloc, &a->next_state);
}

void* mingru_create_weights(void* self) {
    Network* n = (Network*)self;
    MinGRUWeights* mw = (MinGRUWeights*)calloc(1, sizeof(MinGRUWeights));
    mw->hidden = n->hidden;
    mw->num_layers = n->num_layers;
    mw->horizon = n->horizon;
    mw->weights = (Prec*)calloc(n->num_layers, sizeof(Prec));
    return mw;
}

// Stage B3: the minGRU input projection runs on the tensor-core GEMM when NH_GEMM_FUSED=1 (gate kernel unchanged, same aliasing as NOCOPY)
Prec mingru_forward(void* w, Prec x, Prec state,
        void* activations, cudaStream_t stream) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int B = state.shape[1];
    int H = state.shape[2];
    for (int i = 0; i < m->num_layers; i++) {
        Prec state_i = mingru_state_layer(state, i, 0, B);
        Prec fused_out = x.data == a->out.data ? a->next_state : a->out;
        if (nh_small_mm(&x, &m->weights[i], &a->combined[i], NULL, 0, stream)) {
            mingru_gate<<<grid_size(B*H), BLOCK_SIZE, 0, stream>>>(a->out.data, state_i.data, a->combined[i].data, state_i.data, x.data, H, B);
            x = a->out; continue;
        }
        if (rec_fused_try(x.data, m->weights[i].data, state_i.data,
                fused_out.data, B, H, stream)) {
            x = fused_out;
            continue;
        }
        puf_mm(&x, &m->weights[i], &a->combined[i], stream);
#ifdef PUF_MINGRU_NOCOPY
        mingru_gate<<<grid_size(B*H), BLOCK_SIZE, 0, stream>>>(
            a->out.data, state_i.data, a->combined[i].data, state_i.data, x.data, H, B);
#else
        mingru_gate<<<grid_size(B*H), BLOCK_SIZE, 0, stream>>>(
            a->out.data, a->next_state.data,
            a->combined[i].data, state_i.data, x.data, H, B);
        puf_copy(&state_i, &a->next_state, stream);
#endif
        x = a->out;
    }
    return x;
}

Prec mingru_forward_train(void* w, Prec x, Prec state, Prec terminals,
        void* activations, int agent_off, cudaStream_t stream) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int B = (int)x.shape[0];
    for (int i = 0; i < m->num_layers; i++) {
#ifdef PUF_MINGRU_NOCOPY
        a->saved_inputs[i].data=x.data;
#else
        puf_copy(&a->saved_inputs[i], &x, stream);
#endif
        Prec state_i = mingru_state_layer(state, i, agent_off, B);
        puf_mm(&x, &m->weights[i], &a->combined_bufs[i], stream);
        PrefixScan& scan = a->scan_bufs[i];
        scan.combined_ptr = a->combined_bufs[i].data;
        scan.state_ptr = state_i.data;
        scan.input_ptr = a->saved_inputs[i].data;
        scan.terminals_ptr = terminals.data;
        if (getenv("PUF_SCAN_REGS") && (atoi(getenv("PUF_SCAN_REGS")) & 1)) {
            int tile = getenv("PUF_SCAN_REG_TILE") ? atoi(getenv("PUF_SCAN_REG_TILE")) : 4;
            int block = 128;
            int grid = (scan.B * scan.H + block - 1) / block;
#define NH_REG_SCAN(T) mingru_scan_forward_regs<T><<<grid, block, 0, stream>>>(scan)
            if (tile == 2) { NH_REG_SCAN(2); }
            else if (tile == 4) { NH_REG_SCAN(4); }
            else if (tile == 8) { NH_REG_SCAN(8); }
            else { assert(false); }
#undef NH_REG_SCAN
        } else if ((getenv("PUF_SCAN_ROW") && (atoi(getenv("PUF_SCAN_ROW")) & 1))
                || scan.T >= 256 && scan.B * scan.H <= 32768
                || scan.T >= 128 && scan.H <= 32) {
            int tile=getenv("PUF_SCAN_TILE")?atoi(getenv("PUF_SCAN_TILE")):32;
            dim3 grid(scan.B, (scan.H + 31) / 32);
#define NH_SCAN_LAUNCH(T) mingru_scan_forward_row<T><<<grid, dim3(32,T), 0, stream>>>(scan)
            if(tile==4) { NH_SCAN_LAUNCH(4); }
            else if(tile==8) { NH_SCAN_LAUNCH(8); }
            else if(tile==16) { NH_SCAN_LAUNCH(16); }
            else { NH_SCAN_LAUNCH(32); }
#undef NH_SCAN_LAUNCH
        } else {
            int block=getenv("PUF_SCAN_BLOCK")?atoi(getenv("PUF_SCAN_BLOCK")):BLOCK_SIZE;
            mingru_scan_forward<<<(scan.B * scan.H + block - 1)/block, block, 0, stream>>>(scan);
        }
        x = scan.out;
    }
    return x;
}

__global__ void add_kernel(precision_t* __restrict__ dst,
        const precision_t* __restrict__ src, int n) {
    for (int idx = blockIdx.x * blockDim.x + threadIdx.x; idx < n;
            idx += blockDim.x * gridDim.x) {
        dst[idx] = from_float(to_float(dst[idx]) + to_float(src[idx]));
    }
}

Prec mingru_backward(void* w, Prec grad, void* activations, cudaStream_t stream) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    for (int i = m->num_layers - 1; i >= 0; i--) {
        PrefixScan& scan = a->scan_bufs[i];
        if (getenv("PUF_SCAN_REGS") && (atoi(getenv("PUF_SCAN_REGS")) & 2)) {
            int tile = getenv("PUF_SCAN_REG_TILE") ? atoi(getenv("PUF_SCAN_REG_TILE")) : 4;
            int block = 128;
            int grid = (scan.B * scan.H + block - 1) / block;
#define NH_REG_SCAN(T) mingru_scan_backward_regs<T><<<grid, block, 0, stream>>>(scan, grad.data, a->grad_next_state.data)
            if (tile == 2) { NH_REG_SCAN(2); }
            else if (tile == 4) { NH_REG_SCAN(4); }
            else if (tile == 8) { NH_REG_SCAN(8); }
            else { assert(false); }
#undef NH_REG_SCAN
        } else if ((getenv("PUF_SCAN_ROW") && (atoi(getenv("PUF_SCAN_ROW")) & 2))
                || scan.T >= 256 && scan.B * scan.H <= 32768
                || scan.T >= 128 && scan.H <= 32) {
            int tile=getenv("PUF_SCAN_TILE")?atoi(getenv("PUF_SCAN_TILE")):32;
            dim3 grid(scan.B, (scan.H + 31) / 32);
#define NH_SCAN_LAUNCH(T) mingru_scan_backward_row<T><<<grid, dim3(32,T), 0, stream>>>(scan, grad.data, a->grad_next_state.data)
            if(tile==4) { NH_SCAN_LAUNCH(4); }
            else if(tile==8) { NH_SCAN_LAUNCH(8); }
            else if(tile==16) { NH_SCAN_LAUNCH(16); }
            else { NH_SCAN_LAUNCH(32); }
#undef NH_SCAN_LAUNCH
        } else {
            int block=getenv("PUF_SCAN_BLOCK")?atoi(getenv("PUF_SCAN_BLOCK")):BLOCK_SIZE;
            mingru_scan_backward<<<(scan.B * scan.H + block - 1)/block, block, 0, stream>>>(scan, grad.data, a->grad_next_state.data);
        }
        // dW on side stream (per-layer scratch); dX on main continues the bwd chain.
        puf_mm_tn_async_after(&scan.grad_combined, &a->saved_inputs[i],
            &a->wgrad_scratch[i], stream);
        if (getenv("PUF_RESIDUAL_GEMM") && atoi(getenv("PUF_RESIDUAL_GEMM"))) {
            // The scan has already written this layer's residual gradient.
            puf_mm_nn(&scan.grad_combined, &m->weights[i], &scan.grad_input,
                stream, 1.0f, 1.0f);
            grad = a->grad_input_buf;
            grad.data = scan.grad_input.data;
        } else {
            puf_mm_nn(&scan.grad_combined, &m->weights[i], &a->grad_input_buf, stream);
            int n = numel(scan.grad_input.shape);
            add_kernel<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(
                a->grad_input_buf.data, scan.grad_input.data, n);
            grad = a->grad_input_buf;
        }
    }
    return grad;
}

struct Arch {
    Encoder encoder;
    Decoder decoder;
    Network network;
};

struct Activations {
    void* encoder;
    void* decoder;
    void* network;
};

struct Weights {
    void* encoder;
    void* decoder;
    void* network;
};

Prec arch_forward(Arch* p, Weights& w, Activations& activations,
        Prec obs, Prec state, cudaStream_t stream) {
    Prec enc_out = p->encoder.forward(
        w.encoder, activations.encoder, obs, stream);
    Prec h = p->network.forward(
        w.network, enc_out, state, activations.network, stream);
    return p->decoder.forward(w.decoder, activations.decoder, h, stream);
}

void arch_backward(Arch* p, Weights& w,
        Activations& activations, Float grad_logits,
        Float grad_logstd, Float grad_value, cudaStream_t stream) {
    int B = grad_logits.shape[0], TT = grad_logits.shape[1];
    Prec grad_h = p->decoder.backward(w.decoder,
        activations.decoder, *puf_squeeze(&grad_logits, 0),
        grad_logstd, *puf_squeeze(&grad_value, 0), stream);
    grad_h = p->network.backward(w.network,
        *puf_unsqueeze(&grad_h, 0, B, TT), activations.network, stream);
    p->encoder.backward(w.encoder, activations.encoder, grad_h, stream);
    puf_dw_join(stream); // sycn dW GEMMs before muon reads weight grads.
}

Activations arch_reg_train(Arch* p, Weights& w,
        Allocator* acts, Allocator* grads, int B_TT) {
    Activations a;
    a.encoder = calloc(1, p->encoder.activation_size);
    a.decoder = calloc(1, p->decoder.activation_size);
    a.network = calloc(1, sizeof(MinGRUActivations));
    p->encoder.reg_train(w.encoder, a.encoder, acts, grads, B_TT);
    p->decoder.reg_train(w.decoder, a.decoder, acts, grads, B_TT);
    p->network.reg_train(w.network, a.network, acts, grads, B_TT);
    return a;
}

Activations arch_reg_rollout(Arch* p, Weights& w,
        Allocator* acts, int B_inf) {
    Activations a;
    a.encoder = calloc(1, p->encoder.activation_size);
    a.decoder = calloc(1, p->decoder.activation_size);
    a.network = calloc(1, sizeof(MinGRUActivations));
    p->encoder.reg_rollout(w.encoder, a.encoder, acts, B_inf);
    p->decoder.reg_rollout(w.decoder, a.decoder, acts, B_inf);
    p->network.reg_rollout(w.network, a.network, acts, B_inf);
    return a;
}

void weights_init(Arch* p, Weights& w,
        uint64_t* seed, cudaStream_t stream) {
    p->encoder.init_weights(w.encoder, seed, stream);
    p->decoder.init_weights(w.decoder, seed, stream);
    p->network.init_weights(w.network, seed, stream);
}

Weights weights_create(Arch* p, Allocator* params) {
    Weights w;
    w.encoder = p->encoder.create_weights(&p->encoder);
    w.decoder = p->decoder.create_weights(&p->decoder);
    w.network = p->network.create_weights(&p->network);
    p->encoder.reg_params(w.encoder, params);
    p->decoder.reg_params(w.decoder, params);
    p->network.reg_params(w.network, params);
    return w;
}

// Custom architectures for specific envs. Not yet
// happy with the API, but we can't narrow it yet
// because fast, general encoder arch is an
// unsolved research problem.
#include "ocean.cu"

// Build an Arch (ops + dims) for this env. Encoder/decoder algorithms are
// fixed at compile time; hidden_size/num_layers/horizon parameterize shape.
// Arch has no heap state so this returns by value; callers store it wherever.
Arch build_arch(int input_size, int hidden_size,
        int num_layers, int decoder_output_size, bool is_continuous, int horizon) {
    Encoder encoder = {
        .forward = encoder_forward,
        .backward = encoder_backward,
        .init_weights = encoder_init_weights,
        .reg_params = encoder_reg_params,
        .reg_train = encoder_reg_train,
        .reg_rollout = encoder_reg_rollout,
        .create_weights = encoder_create_weights,
        .in_dim = input_size, .out_dim = hidden_size,
        .activation_size = sizeof(EncoderActivations),
    };
    create_custom_encoder(&encoder);
    Decoder decoder = {
        .forward = decoder_forward,
        .backward = decoder_backward,
        .init_weights = decoder_init_weights,
        .reg_params = decoder_reg_params,
        .reg_train = decoder_reg_train,
        .reg_rollout = decoder_reg_rollout,
        .create_weights = decoder_create_weights,
        .hidden_dim = hidden_size,
        .output_dim = decoder_output_size,
        .continuous = is_continuous,
        .activation_size = sizeof(DecoderActivations),
    };
    create_custom_decoder(&decoder);
    Network network = {
        .forward = mingru_forward,
        .forward_train = mingru_forward_train,
        .backward = mingru_backward,
        .init_weights = mingru_init_weights,
        .reg_params = mingru_reg_params,
        .reg_train = mingru_reg_train,
        .reg_rollout = mingru_reg_rollout,
        .create_weights = mingru_create_weights,
        .hidden = hidden_size,
        .num_layers = num_layers,
        .horizon = horizon,
    };
    return Arch{
        .encoder = encoder, .decoder = decoder, .network = network,
    };
}

__global__ void muon_sum_sq_partials(float* __restrict__ partials,
        const precision_t* __restrict__ src, int n) {
    __shared__ float sdata[256];
    int tid = threadIdx.x;
    float sum = 0.0f;
    for (int i = blockIdx.x * blockDim.x + tid; i < n; i += blockDim.x * gridDim.x) {
        float v = to_float(src[i]);
        sum += v * v;
    }
    sdata[tid] = sum;
    block_reduce_sum(sdata, &partials[blockIdx.x], tid, blockDim.x, 1);
}

__global__ void muon_sum_sq_reduce(float* __restrict__ out,
        const float* __restrict__ partials, int num_blocks) {
    __shared__ float sdata[256];
    int tid = threadIdx.x;
    sdata[tid] = (tid < num_blocks) ? partials[tid] : 0.0f;
    block_reduce_sum(sdata, out, tid, blockDim.x, 1);
}

// Global grad clip by L2, then Nesterov into f32 momentum buffer.
__global__ void muon_clip_nesterov(float* __restrict__ mb,
        precision_t* __restrict__ gc, const float* __restrict__ sum_sq_ptr,
        float max_norm, float eps, float mu, int n) {
    float clip_coef = fminf(max_norm / (sqrtf(*sum_sq_ptr) + eps), 1.0f);
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        float g = to_float(gc[idx]) * clip_coef;
        float m = mu * mb[idx] + g;
        mb[idx] = m;
        gc[idx] = from_float(g + mu * m);
    }
}

// x *= 1 / max(sqrt(sum_sq), eps)  — NS input normalize
__global__ void muon_l2_normalize(precision_t* __restrict__ dst,
        const float* __restrict__ sum_sq_ptr, float eps, int n) {
    float inv_norm = 1.0f / fmaxf(sqrtf(*sum_sq_ptr), eps);
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        dst[idx] = from_float(to_float(dst[idx]) * inv_norm);
    }
}

// dst = scale * src  (write NS result + aspect scale into flat grad buffer)
__global__ void muon_store_update(precision_t* __restrict__ dst,
        const precision_t* __restrict__ src, float scale, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        dst[idx] = from_float(scale * to_float(src[idx]));
    }
}

// wb = wb * (1 - lr*wd) - lr * update  (update already scaled; one call for all params)
__global__ void muon_store_apply_cast(precision_t* __restrict__ update,
        const precision_t* __restrict__ src, float* __restrict__ weights,
        precision_t* __restrict__ params, const float* __restrict__ lr_ptr,
        float scale, float wd, int n) {
    float lr = *lr_ptr;
    float wd_scale = 1.0f - lr * wd;
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) {
        precision_t u = from_float(scale * to_float(src[i]));
        update[i] = u;
        float w = weights[i] * wd_scale - lr * to_float(u);
        weights[i] = w;
        params[i] = from_float(w);
    }
}

__global__ void muon_apply_cast(float* __restrict__ weights,
        precision_t* __restrict__ params, const precision_t* __restrict__ update,
        const float* __restrict__ lr_ptr, float wd, int n) {
    float lr = *lr_ptr;
    float wd_scale = 1.0f - lr * wd;
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) {
        float w = weights[i] * wd_scale - lr * to_float(update[i]);
        weights[i] = w;
        params[i] = from_float(w);
    }
}

__global__ void muon_weight_update(float* __restrict__ wb,
        const precision_t* __restrict__ update,
        const float* __restrict__ lr_ptr, float wd, int n) {
    float lr = *lr_ptr;
    float wd_scale = 1.0f - lr * wd;
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        wb[idx] = wb[idx] * wd_scale - lr * to_float(update[idx]);
    }
}

#ifdef PUF_MUON_BATCH_NORM
struct MuonNormDesc { long offset; int n, blocks; };
__global__ void muon_norm_batch_partials(float* partials, const precision_t* src, const MuonNormDesc* desc
    ) {
    int param=blockIdx.y,block=blockIdx.x;
    MuonNormDesc d=desc[param];
    if (block >= d.blocks) return;
    __shared__ float sdata[256];
    int tid=threadIdx.x;float sum=0.0f;
    for(int i=block*256+tid;i<d.n;i+=256*d.blocks) { float v=to_float(src[d.offset+i]);sum+=v*v; }
    sdata[tid]=sum;
    block_reduce_sum(sdata,&partials[param*256+block],tid,256,1);
}
__global__ void muon_norm_batch_reduce(float* out,const float* partials,const MuonNormDesc* desc) {
    __shared__ float sdata[256];int tid=threadIdx.x;
    sdata[tid]=tid<desc[blockIdx.x].blocks?partials[blockIdx.x*256+tid]:0.0f;
    block_reduce_sum(sdata,&out[blockIdx.x],tid,256,1);
}
__global__ void muon_norm_batch_apply(precision_t* dst,const float* norms,const MuonNormDesc* desc
    ) {
    int param=blockIdx.y,block=blockIdx.x;
    MuonNormDesc d=desc[param];if(block>=d.blocks)return;
    float inv_norm=1.0f/fmaxf(sqrtf(norms[param]),1e-7f);
    for(int i=block*256+threadIdx.x;i<d.n;i+=256*d.blocks)
        dst[d.offset+i]=from_float(to_float(dst[d.offset+i])*inv_norm);
}
#endif


#ifdef PUF_MUON_OUTPLACE
#include <cublasLt.h>
#include <vector>
struct OutplacePlan { int M,N,K; cublasLtMatmulDesc_t desc; cublasLtMatrixLayout_t a,b,c; cublasLtMatmulAlgo_t algo; };
thread_local cublasLtHandle_t outplace_handle=nullptr;
thread_local std::vector<OutplacePlan> outplace_plans;
static OutplacePlan& outplace_plan(int M,int N,int K) {
    for(auto& p:outplace_plans)if(p.M==M&&p.N==N&&p.K==K)return p;
    if(!outplace_handle)assert(cublasLtCreate(&outplace_handle)==CUBLAS_STATUS_SUCCESS);
    OutplacePlan p={};p.M=M;p.N=N;p.K=K;
    assert(cublasLtMatmulDescCreate(&p.desc,CUBLAS_COMPUTE_32F,CUDA_R_32F)==CUBLAS_STATUS_SUCCESS);
    assert(cublasLtMatrixLayoutCreate(&p.a,CUDA_R_16BF,N,K,N)==CUBLAS_STATUS_SUCCESS);
    assert(cublasLtMatrixLayoutCreate(&p.b,CUDA_R_16BF,K,M,K)==CUBLAS_STATUS_SUCCESS);
    assert(cublasLtMatrixLayoutCreate(&p.c,CUDA_R_16BF,N,M,N)==CUBLAS_STATUS_SUCCESS);
    cublasLtMatmulPreference_t pref;cublasLtMatmulPreferenceCreate(&pref);
    size_t workspace=4UL<<20;uint32_t reductions=CUBLASLT_REDUCTION_SCHEME_COMPUTE_TYPE;
    cublasLtMatmulPreferenceSetAttribute(pref,CUBLASLT_MATMUL_PREF_MAX_WORKSPACE_BYTES,&workspace,sizeof(workspace));
    cublasLtMatmulPreferenceSetAttribute(pref,CUBLASLT_MATMUL_PREF_REDUCTION_SCHEME_MASK,&reductions,sizeof(reductions));
    const char* rank_env = getenv("PUF_OUTPLACE_RANK");
    cublasLtMatmulHeuristicResult_t results[4]; int count = 0;
    int requested = rank_env ? 4 : 1;
    assert(cublasLtMatmulAlgoGetHeuristic(outplace_handle,p.desc,p.a,p.b,p.c,p.c,pref,requested,results,&count)==CUBLAS_STATUS_SUCCESS && count>0);
    int rank = rank_env ? atoi(rank_env) : 0;
    assert(rank >= 0 && rank < 4);
    if (rank >= count) rank = 0;
    assert(results[rank].state == CUBLAS_STATUS_SUCCESS);
    p.algo = results[rank].algo;
    if (rank_env) fprintf(stderr,"OUTPLACE_RANK M=%d N=%d K=%d requested=%s selected=%d choices=%d workspace=%zu\n",M,N,K,rank_env,rank,count,results[rank].workspaceSize);
    cublasLtMatmulPreferenceDestroy(pref);outplace_plans.push_back(p);return outplace_plans.back();
}
static void outplace_mm(Prec* A,Prec* B,Prec* C,Prec* D,cudaStream_t stream,float alpha,float beta) {
    int M=A->shape[0],K=A->shape[1],N=B->shape[1];auto& p=outplace_plan(M,N,K);
    void* workspace=nullptr;
    for(int i=0;i<g_num_cublas_streams;i++)if(g_cublas_streams[i].stream==stream){workspace=g_cublas_streams[i].workspace;break;}
    assert(workspace);
    assert(cublasLtMatmul(outplace_handle,p.desc,&alpha,B->data,p.a,A->data,p.b,&beta,C->data,p.c,D->data,p.c,&p.algo,workspace,4UL<<20,stream)==CUBLAS_STATUS_SUCCESS);
}
#endif

constexpr double ns_coeffs[5][3] = {
    {4.0848, -6.8946, 2.9270},
    {3.9505, -6.3029, 2.6377},
    {3.7418, -5.5913, 2.3037},
    {2.8769, -3.1427, 1.2046},
    {2.8366, -3.0525, 1.2012},
};

// Muon optimizer. Our benchmarks show this is a major
// upgrade over Adam (weight decay not needed in RL).
#include <algorithm>
#include <vector>

// Experimental BF16-only small-matrix Newton-Schulz fusion. Each CTA owns
// one complete matrix and preserves every BF16 intermediate and all5steps.
#include <mma.h>
#include <type_traits>
struct MuonFusedDesc { long offset; int R, C; };
__device__ __constant__ float muon_fused_coeffs[5][3] = {
    {4.0848f,-6.8946f,2.9270f}, {3.9505f,-6.3029f,2.6377f},
    {3.7418f,-5.5913f,2.3037f}, {2.8769f,-3.1427f,1.2046f},
    {2.8366f,-3.0525f,1.2012f}
};
template<bool TRANS_B>
__device__ void muon_small_mm(const __nv_bfloat16* A,
        const __nv_bfloat16* B, __nv_bfloat16* C,
        const __nv_bfloat16* add, int M, int N, int K,
        float alpha, float beta, float* scratch) {
    using namespace nvcuda;
    int warp=threadIdx.x/32, lane=threadIdx.x%32;
    int tiles=(M/16)*(N/16);
    for(int tile=warp;tile<tiles;tile+=blockDim.x/32) {
        int row=tile/(N/16)*16, col=tile%(N/16)*16;
        wmma::fragment<wmma::matrix_a,16,16,16,__nv_bfloat16,wmma::row_major> a;
        wmma::fragment<wmma::accumulator,16,16,16,float> acc;
        wmma::fill_fragment(acc,0.0f);
        for(int k=0;k<K;k+=16) {
            wmma::load_matrix_sync(a,A+row*64+k,64);
            if constexpr(TRANS_B) {
                wmma::fragment<wmma::matrix_b,16,16,16,__nv_bfloat16,wmma::col_major> b;
                wmma::load_matrix_sync(b,B+col*64+k,64);
                wmma::mma_sync(acc,a,b,acc);
            } else {
                wmma::fragment<wmma::matrix_b,16,16,16,__nv_bfloat16,wmma::row_major> b;
                wmma::load_matrix_sync(b,B+k*64+col,64);
                wmma::mma_sync(acc,a,b,acc);
            }
        }
        float* out=scratch+warp*256;
        wmma::store_matrix_sync(out,acc,16,wmma::mem_row_major);
        __syncwarp();
        for(int j=lane;j<256;j+=32) {
            int off=(row+j/16)*64+col+j%16;
            float value=alpha*out[j];
            if(add) value+=beta*__bfloat162float(add[off]);
            C[off]=__float2bfloat16(value);
        }
        __syncwarp();
    }
    __syncthreads();
}
__global__ void muon_fused_small(__nv_bfloat16* grads,const MuonFusedDesc* desc) {
    MuonFusedDesc d=desc[blockIdx.x];
    int M=min(d.R,d.C),N=max(d.R,d.C);
    int PM=(M+15)/16*16,PN=(N+15)/16*16;
    __shared__ __align__(32) __nv_bfloat16 sm[4*64*64];
    __shared__ __align__(32) float scratch[8*256];
    __nv_bfloat16 *x=sm,*y=sm+4096,*gram=sm+8192,*gram2=sm+12288;
    for(int off=threadIdx.x;off<4096;off+=blockDim.x) {
        int row=off/64,col=off%64;
        float value=0.0f;
        if(row<M && col<N) {
            int index=d.R>d.C ? col*d.C+row : row*d.C+col;
            value=__bfloat162float(grads[d.offset+index]);
        }
        x[off]=__float2bfloat16(value);
    }
    __syncthreads();
    for(int step=0;step<5;step++) {
        muon_small_mm<true>(x,x,gram,NULL,PM,PM,PN,1.0f,0.0f,scratch);
        muon_small_mm<false>(gram,gram,gram2,gram,PM,PM,PM,
            muon_fused_coeffs[step][2],muon_fused_coeffs[step][1],scratch);
        muon_small_mm<false>(gram2,x,y,x,PM,PN,PM,
            1.0f,muon_fused_coeffs[step][0],scratch);
        __nv_bfloat16* tmp=x;x=y;y=tmp;
    }
    float scale=sqrtf(fmaxf(1.0f,(float)d.R/(float)d.C));
    for(int i=threadIdx.x;i<d.R*d.C;i+=blockDim.x) {
        int row=i/d.C,col=i%d.C;
        int off=d.R>d.C ? col*64+row : row*64+col;
        grads[d.offset+i]=__float2bfloat16(scale*__bfloat162float(x[off]));
    }
}

/* PUF_MUON_GROUPED: Newton-Schulz for every matrix at once. Each matrix is held wide (M = min(R, C) rows, padded to 16) in
   ping-pong buffers; one launch per stage (gram, polynomial, update) covers all matrices, 32x32 output tiles, one warp per
   16x16 fragment over the full K (no split-K, no atomics: deterministic). Same coefficients and bf16 rounding points as the
   per-matrix cuBLAS path; only the fp32 summation order differs. */
struct MuonGDesc { long goff, xo, go; int R, C, PM, PN; };
__global__ void muon_g_load(const __nv_bfloat16* __restrict__ grads, __nv_bfloat16* __restrict__ xa, const MuonGDesc* __restrict__ desc) {
    MuonGDesc d = desc[blockIdx.y]; int M = min(d.R, d.C), N = max(d.R, d.C); long n = (long)d.PM * d.PN;
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (long)gridDim.x * blockDim.x) {
        int r = (int)(i / d.PN), c = (int)(i % d.PN);
        __nv_bfloat16 v = __float2bfloat16(0.0f);
        if (r < M && c < N) v = grads[d.goff + (d.R > d.C ? (long)c * d.C + r : (long)r * d.C + c)];
        xa[d.xo + i] = v;
    }
}
#define MUON_G_KCH 256
template<int OP>
__global__ void muon_g_gemm(const MuonGDesc* __restrict__ desc, const int4* __restrict__ tiles,
        __nv_bfloat16* xa, __nv_bfloat16* xb, __nv_bfloat16* gg, __nv_bfloat16* qq, int step, float* part, const int* poff) {
    using namespace nvcuda;
    __shared__ float scratch[4][256];
    int4 t = tiles[blockIdx.x]; MuonGDesc d = desc[t.x];
    int warp = threadIdx.x >> 5, lane = threadIdx.x & 31, PM = d.PM, PN = d.PN;
    int row = t.y + (warp >> 1) * 16, col = t.z + (warp & 1) * 16;
    if (row >= PM || col >= (OP == 2 ? PN : PM)) return;
    const __nv_bfloat16* src = ((step & 1) ? xb : xa) + d.xo;
    __nv_bfloat16* dst = ((step & 1) ? xa : xb) + d.xo;
    __nv_bfloat16* G = gg + d.go; __nv_bfloat16* Q = qq + d.go;
    wmma::fragment<wmma::accumulator,16,16,16,float> acc; wmma::fill_fragment(acc, 0.0f);
    if (OP == 0) { /* t.w = K chunk; the 32x32 fp32 partial goes to part + poff[blockIdx.x] */
        int k0 = t.w * MUON_G_KCH, k1 = min(PN, k0 + MUON_G_KCH);
        for (int k = k0; k < k1; k += 16) {
            wmma::fragment<wmma::matrix_a,16,16,16,__nv_bfloat16,wmma::row_major> a;
            wmma::fragment<wmma::matrix_b,16,16,16,__nv_bfloat16,wmma::col_major> b;
            wmma::load_matrix_sync(a, src + (long)row * PN + k, PN); wmma::load_matrix_sync(b, src + (long)col * PN + k, PN);
            wmma::mma_sync(acc, a, b, acc);
        }
    } else {
        const __nv_bfloat16* A = OP == 1 ? G : Q;
        for (int k = 0; k < PM; k += 16) {
            wmma::fragment<wmma::matrix_a,16,16,16,__nv_bfloat16,wmma::row_major> a;
            wmma::fragment<wmma::matrix_b,16,16,16,__nv_bfloat16,wmma::row_major> b;
            wmma::load_matrix_sync(a, A + (long)row * PM + k, PM);
            if (OP == 1) wmma::load_matrix_sync(b, G + (long)k * PM + col, PM); else wmma::load_matrix_sync(b, src + (long)k * PN + col, PN);
            wmma::mma_sync(acc, a, b, acc);
        }
    }
    if (OP == 0) { wmma::store_matrix_sync(part + poff[blockIdx.x] + (warp >> 1) * 16 * 32 + (warp & 1) * 16, acc, 32, wmma::mem_row_major); return; }
    float* out = scratch[warp]; wmma::store_matrix_sync(out, acc, 16, wmma::mem_row_major); __syncwarp();
    for (int j = lane; j < 256; j += 32) {
        int r = row + j / 16, c = col + j % 16; float v = out[j];
        if (OP == 1) Q[(long)r * PM + c] = __float2bfloat16(muon_fused_coeffs[step][2] * v + muon_fused_coeffs[step][1] * __bfloat162float(G[(long)r * PM + c]));
        else dst[(long)r * PN + c] = __float2bfloat16(v + muon_fused_coeffs[step][0] * __bfloat162float(src[(long)r * PN + c]));
    }
}
__global__ void muon_g_reduce(const MuonGDesc* __restrict__ desc, const int4* __restrict__ tiles, const int* __restrict__ roff,
        const float* __restrict__ part, __nv_bfloat16* gg) { /* t.w = chunks; partials summed in chunk order */
    int4 t = tiles[blockIdx.x]; MuonGDesc d = desc[t.x]; const float* p = part + roff[blockIdx.x];
    for (int j = threadIdx.x; j < 1024; j += blockDim.x) {
        int r = t.y + j / 32, c = t.z + j % 32;
        if (r >= d.PM || c >= d.PM) continue;
        float s = 0.0f; for (int ch = 0; ch < t.w; ch++) s += p[ch * 1024 + j];
        gg[d.go + (long)r * d.PM + c] = __float2bfloat16(s);
    }
}
__global__ void muon_g_store(__nv_bfloat16* __restrict__ out, const __nv_bfloat16* __restrict__ y, const MuonGDesc* __restrict__ desc) {
    MuonGDesc d = desc[blockIdx.y]; long n = (long)d.R * d.C; float scale = sqrtf(fmaxf(1.0f, (float)d.R / (float)d.C));
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (long)gridDim.x * blockDim.x) {
        int r = (int)(i / d.C), c = (int)(i % d.C);
        out[d.goff + i] = __float2bfloat16(scale * __bfloat162float(y[d.xo + (d.R > d.C ? (long)c * d.PN + r : (long)r * d.PN + c)]));
    }
}
__global__ void muon_g_compare(const __nv_bfloat16* __restrict__ ref, const __nv_bfloat16* __restrict__ got, const MuonGDesc* __restrict__ desc,
        unsigned int* stats, int count) {
    MuonGDesc d = desc[blockIdx.y]; long n = (long)d.R * d.C; float md = 0.0f, mr = 0.0f;
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (long)gridDim.x * blockDim.x) {
        float r = __bfloat162float(ref[d.goff + i]), g = __bfloat162float(got[d.goff + i]);
        md = fmaxf(md, fabsf(r - g)); mr = fmaxf(mr, fabsf(r));
    }
    atomicMax(&stats[blockIdx.y], __float_as_uint(md)); atomicMax(&stats[count + blockIdx.y], __float_as_uint(mr));
}
struct MuonBatch {
    int R, C, M, lane;
    bool active;
    std::vector<int> regs;
    Prec xbuf, gram, gram_buf;
    precision_t **xptr, **bufptr, **gptr, **gbptr;
};
struct Muon {
    int g_mode = 0, g_count = 0, g_ntiles[4] = {0, 0, 0, 0}; /* PUF_MUON_GROUPED: 1 = grouped NS, 2 = shadow check against the per-matrix path */
    MuonGDesc* g_desc = NULL; int4* g_tiles[4] = {NULL, NULL, NULL, NULL}; int *g_poff = NULL, *g_roff = NULL; float* g_part = NULL;
    __nv_bfloat16 *g_xa = NULL, *g_xb = NULL, *g_g = NULL, *g_q = NULL, *g_shadow = NULL, *g_in = NULL; unsigned int* g_stats = NULL; long g_total = 0;
    std::vector<unsigned char> g_selected; std::vector<int> g_R, g_C;
    MuonFusedDesc* fused_desc = NULL;
    int fused_count = 0;
    std::vector<unsigned char> fused_selected;
    bool profile_matrices, batch_matrices;
    std::vector<int> order, assigned_lane, group_id;
    std::vector<long> offsets;
    std::vector<cudaEvent_t> matrix_start, matrix_end;
    std::vector<MuonBatch*> groups;
#ifdef PUF_MUON_PARALLEL
    int lanes;
    cudaStream_t lane_stream[4];
    cudaEvent_t lane_start, lane_end[4];
    Prec lane_gram[4], lane_gram_buf[4], lane_x[4];
#endif
#ifdef PUF_MUON_BATCH_NORM
    MuonNormDesc* norm_desc;
    float *batch_partials,*batch_norms;
    int norm_count;
#endif
    double momentum;
    // Scalars / scratch: raw device ptrs. Tensors: allocator.
    float* lr;
    float* grad_norm;
    float* ns_norm;
    float* norm_partials;  // 256
    Float mb;              // flat momentum buffer (param-sized)
    Prec gram, gram_buf, x_buf;
    Allocator* param_alloc;
};

void muon_grouped_report(Muon* m, long epoch, const precision_t* grads) {
    if (m->g_mode != 2) return;
    assert(cudaDeviceSynchronize() == cudaSuccess);
    if (getenv("PUF_MUON_GDUMP") && atol(getenv("PUF_MUON_GDUMP")) == epoch) { /* last optimizer step of this epoch: normalized input, reference and grouped outputs */
        const char* dir = getenv("PUF_MUON_GDUMP_DIR"); std::vector<__nv_bfloat16> h(m->g_total); char path[1024];
        const void* src[3] = {m->g_in, grads, m->g_shadow}; const char* nm[3] = {"input", "reference", "grouped"};
        for (int k = 0; k < 3; k++) { cudaMemcpy(h.data(), src[k], m->g_total * 2, cudaMemcpyDeviceToHost); snprintf(path, sizeof path, "%s/%s.bf16", dir, nm[k]);
            FILE* f = fopen(path, "wb"); fwrite(h.data(), 2, m->g_total, f); fclose(f); }
        std::vector<MuonGDesc> ds(m->g_count); cudaMemcpy(ds.data(), m->g_desc, ds.size() * sizeof(MuonGDesc), cudaMemcpyDeviceToHost);
        snprintf(path, sizeof path, "%s/matrices.txt", dir); FILE* f = fopen(path, "w");
        for (auto& d : ds) fprintf(f, "%ld %d %d\n", d.goff, d.R, d.C); fclose(f);
        fprintf(stderr, "MUON_GDUMP epoch=%ld dir=%s\n", epoch, dir);
    }
    std::vector<unsigned int> s(2 * m->g_count); cudaMemcpy(s.data(), m->g_stats, s.size() * sizeof(unsigned int), cudaMemcpyDeviceToHost);
    cudaMemset(m->g_stats, 0, s.size() * sizeof(unsigned int));
    float worst = 0, wd = 0, wr = 0; int wi = 0; std::vector<float> rel(m->g_count);
    for (int k = 0; k < m->g_count; k++) { float d, r; memcpy(&d, &s[k], 4); memcpy(&r, &s[m->g_count + k], 4); rel[k] = r > 0 ? d / r : 0;
        if (rel[k] > worst) { worst = rel[k]; wi = k; wd = d; wr = r; }
        if (epoch % 50 == 0) fprintf(stderr, "MUON_GCHECK_MAT epoch=%ld mat=%d R=%d C=%d max_abs_diff=%.3e max_abs_ref=%.3e rel=%.3e\n", epoch, k, m->g_R[k], m->g_C[k], d, r, rel[k]); }
    std::vector<float> sr = rel; std::sort(sr.begin(), sr.end());
    fprintf(stderr, "MUON_GCHECK epoch=%ld worst_rel=%.3e (mat %d %dx%d diff %.3e ref %.3e) median_rel=%.3e\n", epoch, worst, wi, m->g_R[wi], m->g_C[wi], wd, wr, sr[sr.size() / 2]);
}
void muon_init(Muon* m, Allocator* param_alloc, double momentum, Allocator* alloc) {
    new (m) Muon();
    m->momentum = momentum;
#ifdef PUF_MUON_BATCH_NORM
    MuonNormDesc* host=(MuonNormDesc*)calloc(param_alloc->num_regs,sizeof(MuonNormDesc));
    long norm_offset=0;int norm_count=0;
    for(int i=0;i<param_alloc->num_regs;i++) {
        auto& e=param_alloc->regs[i];long n=numel(e.shape);
        if(ndim(e.shape)>=2)host[norm_count++]={norm_offset,(int)n,min((int)grid_size(n),256)};
        norm_offset+=n;
    }
    m->norm_count=norm_count;
    assert(cudaMalloc(&m->norm_desc,norm_count*sizeof(MuonNormDesc))==cudaSuccess);
    assert(cudaMalloc(&m->batch_partials,norm_count*256*sizeof(float))==cudaSuccess);
    assert(cudaMalloc(&m->batch_norms,norm_count*sizeof(float))==cudaSuccess);
    assert(cudaMemcpy(m->norm_desc,host,norm_count*sizeof(MuonNormDesc),cudaMemcpyHostToDevice)==cudaSuccess);
    free(host);
#endif
    if (const char* option=getenv("PUF_MUON_FUSED_SMALL")) {
        static_assert(std::is_same<precision_t,__nv_bfloat16>::value,
            "The isolated fused Muon experiment requires BF16");
        int limit=atoi(option);
        assert(limit==32 || limit==64);
        std::vector<MuonFusedDesc> selected;
        m->fused_selected.resize(param_alloc->num_regs,0);
        long offset=0;
        for(int i=0;i<param_alloc->num_regs;i++) {
            AllocEntry& e=param_alloc->regs[i];long n=numel(e.shape);
            if(ndim(e.shape)>=2) {
                int R=e.shape[0],C=n/R;
                if(R<=limit && C<=limit) {
                    selected.push_back({offset,R,C});m->fused_selected[i]=1;
                }
            }
            offset+=n;
        }
        m->fused_count=selected.size();
        assert(m->fused_count>0);
        assert(cudaMalloc(&m->fused_desc,selected.size()*sizeof(MuonFusedDesc))==cudaSuccess);
        assert(cudaMemcpy(m->fused_desc,selected.data(),selected.size()*sizeof(MuonFusedDesc),cudaMemcpyHostToDevice)==cudaSuccess);
        fprintf(stderr,"MUON_FUSED_SMALL count=%d limit=%d\n",m->fused_count,limit);
    }
    if (const char* option = getenv("PUF_MUON_GROUPED")) {
        m->g_mode = atoi(option);
        if (m->g_mode) {
            std::vector<MuonGDesc> ds; std::vector<int4> tl[4]; std::vector<int> poff, roff; long off = 0, xo = 0, go = 0, pe = 0;
            m->g_selected.assign(param_alloc->num_regs, 0);
            for (int i = 0; i < param_alloc->num_regs; i++) {
                AllocEntry& e = param_alloc->regs[i]; long n = numel(e.shape);
                if (ndim(e.shape) >= 2) {
                    int R = e.shape[0], C = n / R, PM = (std::min(R, C) + 15) / 16 * 16, PN = (std::max(R, C) + 15) / 16 * 16, k = ds.size();
                    ds.push_back({off, xo, go, R, C, PM, PN}); m->g_R.push_back(R); m->g_C.push_back(C);
                    int nch = (PN + MUON_G_KCH - 1) / MUON_G_KCH;
                    for (int r = 0; r < PM; r += 32) {
                        for (int c = 0; c < PM; c += 32) {
                            tl[3].push_back(make_int4(k, r, c, nch)); roff.push_back((int)pe);
                            for (int ch = 0; ch < nch; ch++) { tl[0].push_back(make_int4(k, r, c, ch)); poff.push_back((int)pe); pe += 1024; }
                            tl[1].push_back(make_int4(k, r, c, 0));
                        }
                        for (int c = 0; c < PN; c += 32) tl[2].push_back(make_int4(k, r, c, 0));
                    }
                    xo += (long)PM * PN; go += (long)PM * PM; m->g_selected[i] = 1;
                }
                off += n;
            }
            m->g_count = ds.size();
            assert(cudaMalloc(&m->g_desc, ds.size() * sizeof(MuonGDesc)) == cudaSuccess);
            assert(cudaMemcpy(m->g_desc, ds.data(), ds.size() * sizeof(MuonGDesc), cudaMemcpyHostToDevice) == cudaSuccess);
            assert(cudaMalloc(&m->g_part, pe * sizeof(float)) == cudaSuccess); cudaMemset(m->g_part, 0, pe * sizeof(float));
            assert(cudaMalloc(&m->g_poff, poff.size() * sizeof(int)) == cudaSuccess); cudaMemcpy(m->g_poff, poff.data(), poff.size() * sizeof(int), cudaMemcpyHostToDevice);
            assert(cudaMalloc(&m->g_roff, roff.size() * sizeof(int)) == cudaSuccess); cudaMemcpy(m->g_roff, roff.data(), roff.size() * sizeof(int), cudaMemcpyHostToDevice);
            for (int k = 0; k < 4; k++) { m->g_ntiles[k] = tl[k].size(); assert(cudaMalloc(&m->g_tiles[k], tl[k].size() * sizeof(int4)) == cudaSuccess);
                assert(cudaMemcpy(m->g_tiles[k], tl[k].data(), tl[k].size() * sizeof(int4), cudaMemcpyHostToDevice) == cudaSuccess); }
            assert(cudaMalloc(&m->g_xa, xo * sizeof(__nv_bfloat16)) == cudaSuccess); assert(cudaMalloc(&m->g_xb, xo * sizeof(__nv_bfloat16)) == cudaSuccess);
            assert(cudaMalloc(&m->g_g, go * sizeof(__nv_bfloat16)) == cudaSuccess); assert(cudaMalloc(&m->g_q, go * sizeof(__nv_bfloat16)) == cudaSuccess);
            if (m->g_mode == 2) {
                assert(cudaMalloc(&m->g_shadow, param_alloc->total_elems * sizeof(__nv_bfloat16)) == cudaSuccess);
                assert(cudaMalloc(&m->g_in, param_alloc->total_elems * sizeof(__nv_bfloat16)) == cudaSuccess); m->g_total = param_alloc->total_elems;
                assert(cudaMalloc(&m->g_stats, 2 * m->g_count * sizeof(unsigned int)) == cudaSuccess); cudaMemset(m->g_stats, 0, 2 * m->g_count * sizeof(unsigned int));
            }
            fprintf(stderr, "MUON_GROUPED mode=%d matrices=%d tiles gram=%d (chunks of %d) reduce=%d poly=%d update=%d\n", m->g_mode, m->g_count, m->g_ntiles[0], MUON_G_KCH, m->g_ntiles[3], m->g_ntiles[1], m->g_ntiles[2]);
        }
    }
    m->param_alloc = param_alloc;
    cudaMalloc((void**)&m->lr, sizeof(float));
    cudaMalloc((void**)&m->grad_norm, sizeof(float));
    cudaMalloc((void**)&m->ns_norm, sizeof(float));
    cudaMalloc((void**)&m->norm_partials, 256 * sizeof(float));
    m->mb = {.shape = {param_alloc->total_elems}};
    alloc_register(alloc, &m->mb);
    long max_M = 0, max_N = 0;
    for (int _i = 0; _i < param_alloc->num_regs; _i++) {
        AllocEntry& e = param_alloc->regs[_i];
        if (ndim(e.shape) >= 2) {
            long R = e.shape[0], C = numel(e.shape) / R;
            max_M = max(max_M, min(R, C));
            max_N = max(max_N, max(R, C));
#ifdef PUF_MUON_OUTPLACE
            if(getenv("PUF_OUTPLACE") && atoi(getenv("PUF_OUTPLACE"))) {
                int M=min(R,C);outplace_plan(M,M,M);
                outplace_plan(R,C,M);
            }
#endif
        }
    }
    m->gram =     {.shape = {max_M, max_M}};
    m->gram_buf = {.shape = {max_M, max_M}};
    m->x_buf =    {.shape = {max_M, max_N}};
    alloc_register(alloc, &m->gram);
    alloc_register(alloc, &m->gram_buf);
    alloc_register(alloc, &m->x_buf);
#ifdef PUF_MUON_PARALLEL
#ifndef PUF_MUON_BATCH_NORM
#error "Parallel Muon requires batched matrix normalization"
#endif
    const char* lanes = getenv("PUF_MUON_LANES");
    m->lanes = lanes ? atoi(lanes) : 1;
    assert(m->lanes >= 1 && m->lanes <= 4);
    if (m->lanes > 1) {
        cudaEventCreateWithFlags(&m->lane_start, cudaEventDisableTiming);
    }
    for (int lane = 1; lane < m->lanes; lane++) {
        cudaStreamCreateWithFlags(&m->lane_stream[lane], cudaStreamNonBlocking);
        cublas_init_stream(m->lane_stream[lane]);
        cudaEventCreateWithFlags(&m->lane_end[lane], cudaEventDisableTiming);
        m->lane_gram[lane] = {.shape = {max_M, max_M}};
        m->lane_gram_buf[lane] = {.shape = {max_M, max_M}};
        m->lane_x[lane] = {.shape = {max_M, max_N}};
        alloc_register(alloc, &m->lane_gram[lane]);
        alloc_register(alloc, &m->lane_gram_buf[lane]);
        alloc_register(alloc, &m->lane_x[lane]);
    }
#endif
    m->profile_matrices = getenv("PUF_MUON_PROFILE") != NULL;
    m->batch_matrices = getenv("PUF_MUON_BATCHED") && atoi(getenv("PUF_MUON_BATCHED"));
    int nr=param_alloc->num_regs;
    m->order.resize(nr); m->assigned_lane.resize(nr,-1); m->offsets.resize(nr);
    m->group_id.resize(nr,-1);
    long offset=0; int nm=0;
    for(int i=0;i<nr;i++) {
        AllocEntry& e=param_alloc->regs[i];
        m->order[i]=i; m->offsets[i]=offset; offset+=numel(e.shape);
        if(ndim(e.shape)>=2) m->assigned_lane[i]=nm++ % m->lanes;
    }
    if(getenv("PUF_MUON_LIST")) for(int i=0;i<nr;i++) { AllocEntry& e=param_alloc->regs[i];
        fprintf(stderr,"MUON_LIST id=%d ndim=%d R=%ld C=%ld\n",i,ndim(e.shape),e.shape[0],numel(e.shape)/e.shape[0]); }
    if (const char* path=getenv("PUF_MUON_COST_FILE")) {
        FILE* f=fopen(path,"r"); assert(f);
        std::vector<double> costs(nr,0.0); int i,R,C; double ms;
        while(fscanf(f,"%d %d %d %lf",&i,&R,&C,&ms)==4) {
            assert(i>=0 && i<nr);
            AllocEntry& e=param_alloc->regs[i];
            assert(e.shape[0]==R && numel(e.shape)/R==C && ms>0);
            costs[i]=ms;
        }
        fclose(f);
        for(i=0;i<nr;i++) if(m->assigned_lane[i]>=0) assert(costs[i]>0);
        std::stable_sort(m->order.begin(),m->order.end(),[&](int a,int b){return costs[a]>costs[b];});
        double load[4]={};
        for(int i:m->order) if(m->assigned_lane[i]>=0) {
            int lane=0;
            for(int j=1;j<m->lanes;j++) if(load[j]<load[lane]) lane=j;
            m->assigned_lane[i]=lane; load[lane]+=costs[i];
        }
        for(i=0;i<m->lanes;i++) fprintf(stderr,"MUON_PLAN lane=%d estimated_ms=%.6f\n",i,load[i]);
        if(getenv("PUF_MUON_KEEP_ORDER")) for(int i=0;i<nr;i++) m->order[i]=i;
    }
    if(m->profile_matrices) {
        m->matrix_start.resize(nr);m->matrix_end.resize(nr);
        for(int i=0;i<nr;i++) if(m->assigned_lane[i]>=0) {
            assert(cudaEventCreate(&m->matrix_start[i])==cudaSuccess);
            assert(cudaEventCreate(&m->matrix_end[i])==cudaSuccess);
        }
    }
    if(m->batch_matrices) {
        for(int i=0;i<nr;i++) if(m->assigned_lane[i]>=0) {
            AllocEntry& e=param_alloc->regs[i]; int R=e.shape[0],C=numel(e.shape)/R;
            int group=-1;
            for(int j=0;j<(int)m->groups.size();j++) if(m->groups[j]->R==R && m->groups[j]->C==C) {group=j;break;}
            if(group<0) {
                group=m->groups.size(); MuonBatch* g=new MuonBatch();
                g->R=R;g->C=C;g->M=min(R,C);g->lane=m->assigned_lane[i];m->groups.push_back(g);
            }
            m->group_id[i]=group; m->groups[group]->regs.push_back(i);
        }
        int selectR=0,selectC=0;
        if(const char* shape=getenv("PUF_MUON_BATCH_SHAPE")) assert(sscanf(shape,"%dx%d",&selectR,&selectC)==2);
        long limit=getenv("PUF_MUON_BATCH_LIMIT")?atol(getenv("PUF_MUON_BATCH_LIMIT")):0;
        for(MuonBatch* g:m->groups) {
            g->active=g->regs.size()>1 && (!limit || (long)g->R*g->C<=limit)
                && (!selectR || (g->R==selectR && g->C==selectC));
        }
        for(MuonBatch* g:m->groups) if(g->active) {
            long count=g->regs.size();
            g->xbuf={.shape={count,g->R,g->C}};
            g->gram={.shape={count,g->M,g->M}};g->gram_buf={.shape={count,g->M,g->M}};
            alloc_register(alloc,&g->xbuf);alloc_register(alloc,&g->gram);alloc_register(alloc,&g->gram_buf);
            fprintf(stderr,"MUON_BATCH R=%d C=%d count=%ld lane=%d\n",g->R,g->C,count,g->lane);
        }
    }
}

static void muon_bind_batches(Muon* m, Prec grads) {
    for(MuonBatch* g:m->groups) if(g->active) {
        size_t count=g->regs.size(),bytes=count*sizeof(precision_t*);
        std::vector<precision_t*> ptrs(count);
        precision_t*** tables[]={&g->xptr,&g->bufptr,&g->gptr,&g->gbptr};
        for(int kind=0;kind<4;kind++) {
            for(size_t j=0;j<count;j++) {
                if(kind==0) ptrs[j]=grads.data+m->offsets[g->regs[j]];
                if(kind==1) ptrs[j]=g->xbuf.data+j*g->R*g->C;
                if(kind==2) ptrs[j]=g->gram.data+j*g->M*g->M;
                if(kind==3) ptrs[j]=g->gram_buf.data+j*g->M*g->M;
            }
            assert(cudaMalloc(tables[kind],bytes)==cudaSuccess);
            assert(cudaMemcpy(*tables[kind],ptrs.data(),bytes,cudaMemcpyHostToDevice)==cudaSuccess);
        }
    }
}

static void muon_batch_gemm(cublasOperation_t op_a,cublasOperation_t op_b,
        int M,int N,int K,precision_t** A,precision_t** B,precision_t** C,
        int count,cudaStream_t stream,float alpha=1.0f,float beta=0.0f) {
    int lda=op_a==CUBLAS_OP_N?K:M,ldb=op_b==CUBLAS_OP_N?N:K;
    assert(cublasGemmBatchedEx(cublas_handle(stream),op_b,op_a,N,M,K,&alpha,
        (const void* const*)B,CUBLAS_PRECISION,ldb,(const void* const*)A,CUBLAS_PRECISION,lda,
        &beta,(void* const*)C,CUBLAS_PRECISION,N,count,CUBLAS_COMPUTE,CUBLAS_GEMM_DEFAULT)==CUBLAS_STATUS_SUCCESS);
}
__global__ void muon_batch_copy(precision_t** dst,precision_t** src,int n,float scale,bool scaled) {
    int i=blockIdx.x*blockDim.x+threadIdx.x,j=blockIdx.y;
    if(i<n) dst[j][i]=scaled?from_float(scale*to_float(src[j][i])):src[j][i];
}
static void muon_run_batch(MuonBatch* g,cudaStream_t stream) {
    int count=g->regs.size(),R=g->R,C=g->C,M=g->M,n=R*C;
    dim3 grid(grid_size(n),count);
    for(int i=0;i<5;i++) {
        precision_t** src=i%2==0?g->xptr:g->bufptr;
        precision_t** dst=i%2==0?g->bufptr:g->xptr;
        if(R>C) muon_batch_gemm(CUBLAS_OP_T,CUBLAS_OP_N,C,C,R,src,src,g->gptr,count,stream);
        else muon_batch_gemm(CUBLAS_OP_N,CUBLAS_OP_T,R,R,C,src,src,g->gptr,count,stream);
        assert(cudaMemcpyAsync(g->gram_buf.data,g->gram.data,(size_t)count*M*M*sizeof(precision_t),cudaMemcpyDeviceToDevice,stream)==cudaSuccess);
        muon_batch_gemm(CUBLAS_OP_N,CUBLAS_OP_N,M,M,M,g->gptr,g->gptr,g->gbptr,count,stream,
            (float)ns_coeffs[i][2],(float)ns_coeffs[i][1]);
        muon_batch_copy<<<grid,BLOCK_SIZE,0,stream>>>(dst,src,n,1.0f,false);
        if(R>C) muon_batch_gemm(CUBLAS_OP_N,CUBLAS_OP_N,R,C,C,src,g->gbptr,dst,count,stream,1.0f,(float)ns_coeffs[i][0]);
        else muon_batch_gemm(CUBLAS_OP_N,CUBLAS_OP_N,R,C,R,g->gbptr,src,dst,count,stream,1.0f,(float)ns_coeffs[i][0]);
    }
    float scale=sqrtf(fmaxf(1.0f,(float)R/(float)C));
    muon_batch_copy<<<grid,BLOCK_SIZE,0,stream>>>(g->xptr,g->bufptr,n,scale,true);
}
static void muon_profile_report(Muon* m,int trial) {
    if(!m->profile_matrices)return;
    for(int i=0;i<m->param_alloc->num_regs;i++) if(m->assigned_lane[i]>=0) {
        float ms=0;assert(cudaEventElapsedTime(&ms,m->matrix_start[i],m->matrix_end[i])==cudaSuccess);
        AllocEntry& e=m->param_alloc->regs[i];
        fprintf(stderr,"MUON_MATRIX trial=%d id=%d R=%ld C=%ld lane=%d milliseconds=%.9f\n",
            trial,i,e.shape[0],numel(e.shape)/e.shape[0],m->assigned_lane[i],ms);
    }
}

void muon_step(Muon* m, Float weights, Prec grads,
        float max_grad_norm, cudaStream_t stream = 0, precision_t* cast_params = NULL) {
    bool apply_per_matrix = cast_params && getenv("PUF_FUSED_WEIGHT_CAST") &&
        atoi(getenv("PUF_FUSED_WEIGHT_CAST")) == 2;
    if (apply_per_matrix) assert(!m->fused_count && !m->batch_matrices);
#ifdef PUF_LT_MUON
    g_muon_active = true;
#endif
    int n_grad = (int)numel(grads.shape);
    int sum_blocks = min((int)grid_size(n_grad), 256);
    muon_sum_sq_partials<<<sum_blocks, 256, 0, stream>>>(
        m->norm_partials, grads.data, n_grad);
    muon_sum_sq_reduce<<<1, 256, 0, stream>>>(
        m->grad_norm, m->norm_partials, sum_blocks);
    muon_clip_nesterov<<<grid_size(n_grad), BLOCK_SIZE, 0, stream>>>(
        m->mb.data, grads.data, m->grad_norm,
        max_grad_norm, 1e-6f, (float)m->momentum, n_grad);

#ifdef PUF_MUON_BATCH_NORM
    muon_norm_batch_partials<<<dim3(256,m->norm_count),256,0,stream>>>(m->batch_partials,grads.data,m->norm_desc);
    muon_norm_batch_reduce<<<m->norm_count,256,0,stream>>>(m->batch_norms,m->batch_partials,m->norm_desc);
    muon_norm_batch_apply<<<dim3(256,m->norm_count),256,0,stream>>>(grads.data,m->batch_norms,m->norm_desc);
#endif
    if (m->g_mode) muon_g_load<<<dim3(64, m->g_count), 256, 0, stream>>>(grads.data, m->g_xa, m->g_desc);
    if (m->g_mode == 2) cudaMemcpyAsync(m->g_in, grads.data, m->g_total * sizeof(__nv_bfloat16), cudaMemcpyDeviceToDevice, stream);
#ifdef PUF_MUON_PARALLEL
    cudaStream_t main_stream = stream;
    if (m->lanes > 1) {
        // Every matrix must see the globally clipped and normalized gradients.
        cudaEventRecord(m->lane_start, main_stream);
        for (int lane = 1; lane < m->lanes; lane++) {
            cudaStreamWaitEvent(m->lane_stream[lane], m->lane_start, 0);
        }
    }
#endif
    if(m->fused_count) {
        muon_fused_small<<<m->fused_count,256,0,stream>>>(grads.data,m->fused_desc);
    }
    if (m->g_mode) {
        for (int i = 0; i < 5; i++) {
            muon_g_gemm<0><<<m->g_ntiles[0], 128, 0, stream>>>(m->g_desc, m->g_tiles[0], m->g_xa, m->g_xb, m->g_g, m->g_q, i, m->g_part, m->g_poff);
            muon_g_reduce<<<m->g_ntiles[3], 256, 0, stream>>>(m->g_desc, m->g_tiles[3], m->g_roff, m->g_part, m->g_g);
            muon_g_gemm<1><<<m->g_ntiles[1], 128, 0, stream>>>(m->g_desc, m->g_tiles[1], m->g_xa, m->g_xb, m->g_g, m->g_q, i, NULL, NULL);
            muon_g_gemm<2><<<m->g_ntiles[2], 128, 0, stream>>>(m->g_desc, m->g_tiles[2], m->g_xa, m->g_xb, m->g_g, m->g_q, i, NULL, NULL);
        }
        muon_g_store<<<dim3(64, m->g_count), 256, 0, stream>>>(m->g_mode == 2 ? m->g_shadow : grads.data, m->g_xb, m->g_desc);
    }
    // Per-param NS into workspace; write scaled update back into flat grads.
    // 1D params already hold their update in-place (scale 1).
    for (int _i : m->order) {
        AllocEntry& e = m->param_alloc->regs[_i];
        precision_t* gc_ptr = grads.data + m->offsets[_i];
        long ne = numel(e.shape);
        if (ndim(e.shape) < 2) {
            if (apply_per_matrix) {
                muon_apply_cast<<<grid_size(ne), BLOCK_SIZE, 0, main_stream>>>(
                    weights.data + m->offsets[_i], cast_params + m->offsets[_i],
                    gc_ptr, m->lr, 0.0f, (int)ne);
            }
            continue;
        }

        if(m->fused_count && m->fused_selected[_i]) continue;
        if(m->g_mode == 1 && m->g_selected[_i]) continue;

        if(m->batch_matrices) {
            MuonBatch* group=m->groups[m->group_id[_i]];
            if(group->active) {
                if(group->regs[0]==_i) muon_run_batch(group,group->lane?m->lane_stream[group->lane]:main_stream);
                continue;
            }
        }
        long R = e.shape[0], C = ne / R;
        long M = min(R, C);
        bool tall = R > C;
        Prec x = {.data = gc_ptr, .shape = {R, C}};
        Prec x_buf = {.data = m->x_buf.data, .shape = {R, C}};
        Prec gram = {.data = m->gram.data, .shape = {M, M}};
        Prec gram_buf = {.data = m->gram_buf.data, .shape = {M, M}};
#ifdef PUF_MUON_PARALLEL
        int lane = m->assigned_lane[_i];
        stream = lane ? m->lane_stream[lane] : main_stream;
        if (lane) {
            x_buf.data = m->lane_x[lane].data;
            gram.data = m->lane_gram[lane].data;
            gram_buf.data = m->lane_gram_buf[lane].data;
        }
#endif

#ifndef PUF_MUON_BATCH_NORM
        int nblk = min((int)grid_size(ne), 256);
        muon_sum_sq_partials<<<nblk, 256, 0, stream>>>(
            m->norm_partials, x.data, (int)ne);
        muon_sum_sq_reduce<<<1, 256, 0, stream>>>(
            m->ns_norm, m->norm_partials, nblk);
        muon_l2_normalize<<<grid_size(ne), BLOCK_SIZE, 0, stream>>>(
            x.data, m->ns_norm, 1e-7f, (int)ne);

#endif

        if(m->profile_matrices) cudaEventRecordWithFlags(m->matrix_start[_i],stream,cudaEventRecordExternal);
        // 5 steps land in x_buf. 4 = you break it.
        for (int i = 0; i < 5; ++i) {
            Prec& src = (i % 2 == 0) ? x : x_buf;
            Prec& dst = (i % 2 == 0) ? x_buf : x;
            if (tall) {
                puf_mm_tn(&src, &src, &gram, stream);
            } else {
                puf_mm(&src, &src, &gram, stream);
            }
#ifdef PUF_MUON_OUTPLACE
            if(getenv("PUF_OUTPLACE") && atoi(getenv("PUF_OUTPLACE"))) {
            outplace_mm(&gram,&gram,&gram,&gram_buf,stream,(float)ns_coeffs[i][2],(float)ns_coeffs[i][1]);
            if(tall)outplace_mm(&src,&gram_buf,&src,&dst,stream,1.0f,(float)ns_coeffs[i][0]);
            else outplace_mm(&gram_buf,&src,&src,&dst,stream,1.0f,(float)ns_coeffs[i][0]);
            } else {
#endif
            puf_copy(&gram_buf, &gram, stream);
            if(getenv("PUF_MUON_SYMMETRY"))
                puf_mm(&gram, &gram, &gram_buf, stream,
                    (float)ns_coeffs[i][2], (float)ns_coeffs[i][1]);
            else
                puf_mm_nn(&gram, &gram, &gram_buf, stream,
                    (float)ns_coeffs[i][2], (float)ns_coeffs[i][1]);
            puf_copy(&dst, &src, stream);
            if (tall) {
                puf_mm_nn(&src, &gram_buf, &dst,
                    stream, 1.0f, (float)ns_coeffs[i][0]);
            } else {
                puf_mm_nn(&gram_buf, &src, &dst,
                    stream, 1.0f, (float)ns_coeffs[i][0]);
            }
#ifdef PUF_MUON_OUTPLACE
            }
#endif
        }
        float scale = sqrtf(fmaxf(1.0f, (float)R / (float)C));
        if (apply_per_matrix) {
            muon_store_apply_cast<<<grid_size(ne), BLOCK_SIZE, 0, stream>>>(
                gc_ptr, x_buf.data, weights.data + m->offsets[_i],
                cast_params + m->offsets[_i], m->lr, scale, 0.0f, (int)ne);
        } else {
            muon_store_update<<<grid_size(ne), BLOCK_SIZE, 0, stream>>>(
                gc_ptr, x_buf.data, scale, (int)ne);
        }
        if(m->profile_matrices) cudaEventRecordWithFlags(m->matrix_end[_i],stream,cudaEventRecordExternal);
    }
#ifdef PUF_MUON_PARALLEL
    // The flat weight update and next forward pass require every matrix update.
    for (int lane = 1; lane < m->lanes; lane++) {
        cudaEventRecord(m->lane_end[lane], m->lane_stream[lane]);
        cudaStreamWaitEvent(main_stream, m->lane_end[lane], 0);
    }
    stream = main_stream;
#endif
    if (m->g_mode == 2) muon_g_compare<<<dim3(32, m->g_count), 256, 0, stream>>>(grads.data, m->g_shadow, m->g_desc, m->g_stats, m->g_count);
    if (cast_params && !apply_per_matrix) {
        muon_apply_cast<<<grid_size(n_grad), BLOCK_SIZE, 0, stream>>>(
            weights.data, cast_params, grads.data, m->lr, 0.0f, n_grad);
    } else if (!apply_per_matrix) {
        muon_weight_update<<<grid_size(n_grad), BLOCK_SIZE, 0, stream>>>(
            weights.data, grads.data, m->lr, 0.0f, n_grad);
    }
#ifdef PUF_LT_MUON
    g_muon_active = false;
#endif
}

// Train layout is (B, T). Views are sliced each mb; scratch is allocated.
struct TrainGraph {
    Prec mb_state;       // view into train_state (L, A, H); read with agent_off
    Prec mb_obs;         // view (B, T, input_size)
    Float mb_actions;    // view (B, T, num_atns)
    Prec mb_logprobs;    // view (B, T)
    Prec mb_terminals;   // view (B, T)
    Prec mb_rewards;     // view (B, T)
    Prec mb_advantages;  // scratch
    Prec mb_values;      // view: frozen rollout V (vf-clip)
    Prec mb_returns;     // view: aliases mb_gae_v after GAE (V+A)
    Prec mb_action_mask; // view (B, T, mask_size)
    Prec mb_imp;         // scratch
    Prec mb_gae_v;       // scratch: live V in, overwritten with returns
};

void register_train_buffers(TrainGraph& bufs, Allocator* alloc, int B, int T) {
    bufs = (TrainGraph){
        .mb_advantages =    {.shape = {B, T}},
        .mb_imp =           {.shape = {B, T}},
        .mb_gae_v =         {.shape = {B, T}},
    };
    alloc_register(alloc, &bufs.mb_advantages);
    alloc_register(alloc, &bufs.mb_imp);
    alloc_register(alloc, &bufs.mb_gae_v);
}

// TODO: test whether these finite/clamp guards improve continuous-control stability
// or just hide bad logits/actions.
__device__ __forceinline__ float finite_or_clamp(float x, float lo, float hi) {
    if (isnan(x)) {
        return 0.0f;
    }
    if (isinf(x)) {
        return x > 0.0f ? hi : lo;
    }
    return fminf(hi, fmaxf(lo, x));
}

__device__ __forceinline__ float safe_continuous_mean(const precision_t* logits, int idx) {
    return finite_or_clamp(to_float(logits[idx]), -1.0e6f, 1.0e6f);
}

__device__ __forceinline__ float safe_continuous_logstd(const precision_t* logstd, int idx) {
    return finite_or_clamp(to_float(logstd[idx]), -20.0f, 2.0f);
}

enum LossIdx {
    LOSS_PG = 0, LOSS_VF = 1, LOSS_ENT = 2, LOSS_TOTAL = 3,
    LOSS_OLD_APPROX_KL = 4, LOSS_APPROX_KL = 5, LOSS_CLIPFRAC = 6,
    LOSS_IMP = 7,
    LOSS_N = 8, NUM_LOSSES = 9,
};

constexpr int PPO_THREADS = 256;

// Per-env from ENV_HEADER (ocean/<env>/<env>.h).
#ifndef NUM_ATNS
#error "ENV_HEADER must #define NUM_ATNS (number of action heads)"
#endif
#ifndef ACT_SIZES
#error "ENV_HEADER must #define ACT_SIZES { ... } (classes per head)"
#endif
// Exact max head width for this env build — discrete logit cache size.
constexpr int ppo_max_head_classes() {
    constexpr int s[] = ACT_SIZES;
    int m = 0;
    for (int i = 0; i < NUM_ATNS; i++) {
        if (s[i] > m) {
            m = s[i];
        }
    }
    return m > 0 ? m : 1;
}
constexpr int PPO_MAX_HEAD_A = ppo_max_head_classes();

// Fused loss function. PPO clipped loss + value + entropy
// buffers + args are quite complex. We do the entire
// forward + backwards pass for the full loss function in one kernel
struct PPOGraphArgs {
    precision_t* imp;
    const float* actions;
    const precision_t* old_logprobs;
    const precision_t* advantages;
    const precision_t* values;
    const precision_t* returns;
};

struct PPOKernelArgs {
    float* grad_logits;
    float* grad_logstd; // For continuous actions
    float* grad_values_pred;
    const precision_t* logits;
    const precision_t* logstd; // Continuous only
    const precision_t* values_pred;
    const int* act_sizes;
    const precision_t* action_mask; // (N, T, A_total); always present
    int num_atns;
    float clip_coef, vf_clip_coef, vf_coef;
    const float* ent_coef;  // device ptr — host by-value bakes into CUDA graphs
    int T_seq, A_total, N;
    bool is_continuous;
};

struct PPOBufs {
    Float grad_logits, grad_values, grad_logstd;
    Float ppo_partials;
    float* ent_coef;     // device scalar (graphs cannot bake host by-value)
};

void register_ppo_buffers(PPOBufs& bufs, Allocator* alloc, int N, int T, int A_total, bool is_continuous) {
    long total = (long)N * T;
    int ppo_grid = ((int)total + PPO_THREADS - 1) / PPO_THREADS;
    bufs = (PPOBufs){
        .grad_logits = {.shape = {N, T, A_total}},
        .grad_values = {.shape = {N, T, 1}},
        .grad_logstd = {.shape = {N, T, A_total}},
        .ppo_partials = {.shape = {ppo_grid * LOSS_N}},
        .ent_coef = NULL,
    };
    alloc_register(alloc, &bufs.grad_logits);
    alloc_register(alloc, &bufs.grad_values);
    if (is_continuous) {
        alloc_register(alloc, &bufs.grad_logstd);
    }
    alloc_register(alloc, &bufs.ppo_partials);
    cudaMalloc((void**)&bufs.ent_coef, sizeof(float));
}

// Discrete only. mask is always present (env mask or synthetic all-ones).
__device__ __forceinline__ float load_logit_masked(
        const precision_t* __restrict__ logits, int logits_base,
        int logits_offset, int a,
        const precision_t* __restrict__ mask, int mask_base) {
    float l = to_float(logits[logits_base + logits_offset + a]);
    float m = to_float(mask[mask_base + logits_offset + a]);
    if (m == 0.0f) {
        l = -1e4f;
    }
    return l;
}

// Shared by sample_logits + ppo_loss. Fills cache[0..A) (sized PPO_MAX_HEAD_A).
__device__ __forceinline__ float ppo_discrete_logsumexp(
        const precision_t* __restrict__ logits, int logits_base,
        int logits_offset, int A,
        const precision_t* __restrict__ mask, int mask_base,
        float* __restrict__ cache) {
    float max_logit = -INFINITY;
    float sum = 0.0f;
    for (int a = 0; a < A; ++a) {
        float l = load_logit_masked(
            logits, logits_base, logits_offset, a, mask, mask_base);
        cache[a] = l;
        if (l > max_logit) {
            sum *= __expf(max_logit - l);
            max_logit = l;
        }
        sum += __expf(l - max_logit);
    }
    return max_logit + __logf(sum);
}

__device__ __forceinline__ void ppo_continuous_head(
        float mean, float log_std, float action,
        float* out_logp, float* out_entropy) {
    constexpr float HALF_LOG_2PI = 0.9189385332046727f;
    constexpr float HALF_1_PLUS_LOG_2PI = 1.4189385332046727f;
    float std = __expf(log_std);
    float normalized = (action - mean) / std;
    *out_logp = -0.5f * normalized * normalized - HALF_LOG_2PI - log_std;
    *out_entropy = HALF_1_PLUS_LOG_2PI + log_std;
}

// After decoder GEMM, before GAE. One logit walk: live V, ρ, logp=logit-lse.
// logp is written into grad_logits (overwritten with grads after GAE).
__global__ void cache_imp_and_v(
        Prec dec_out,
        const float* __restrict__ actions,
        const precision_t* __restrict__ old_logprobs,
        const precision_t* __restrict__ action_mask,
        Prec logstd,
        const int* __restrict__ act_sizes,
        precision_t* __restrict__ imp_out,
        precision_t* __restrict__ value_out,
        float* __restrict__ logps,
        float* __restrict__ new_lp_out) {
    int NT = (int)dec_out.shape[0] * (int)dec_out.shape[1];
    int fused_cols = (int)dec_out.shape[2];
    int A_total = fused_cols - 1;
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= NT) {
        return;
    }
    int logits_base = idx * fused_cols;
    int at_base = idx * A_total;
    precision_t* logits = dec_out.data;
    value_out[idx] = logits[logits_base + A_total];

    float new_lp = 0.0f;
    if (logstd.data) {
        for (int h = 0; h < NUM_ATNS; ++h) {
            float lp, ent;
            ppo_continuous_head(
                safe_continuous_mean(logits, logits_base + h),
                safe_continuous_logstd(logstd.data, h),
                actions[idx * NUM_ATNS + h], &lp, &ent);
            new_lp += lp;
        }
    } else {
#ifdef PUFFER_NETHACK
        int verb = (int)actions[idx * NUM_ATNS];
#endif
        int logits_offset = 0;
        for (int h = 0; h < NUM_ATNS; ++h) {
            int A = act_sizes[h];
#if defined(PUFFER_NETHACK) && defined(PUF_SKIP_UNUSED_LOGPS)
            if(!nethack_head_used(verb,h)) { logits_offset+=A;continue; }
#endif
            float cache[PPO_MAX_HEAD_A];
            float lse = ppo_discrete_logsumexp(
                logits, logits_base, logits_offset, A,
                action_mask, at_base, cache);
            for (int a = 0; a < A; ++a) {
                logps[at_base + logits_offset + a] = cache[a] - lse;
            }
#ifdef PUFFER_NETHACK
            int used = nethack_head_used(verb, h);
            if (used) {
                int act = (int)actions[idx * NUM_ATNS + h];
                if (h == 0) {
                    float mix = 1.0f;
                    new_lp += nethack_verb_train_logp(
                        action_mask + at_base + logits_offset, A,
                        cache[act] - lse, &mix);
                } else {
                    new_lp += cache[act] - lse;
                }
            }
#else
            new_lp += cache[(int)actions[idx * NUM_ATNS + h]] - lse;
#endif
            logits_offset += A;
        }
    }
    new_lp_out[idx] = new_lp;
    imp_out[idx] = from_float(__expf(new_lp - to_float(old_logprobs[idx])));
}

Prec arch_forward_train(Arch* p, Weights& w,
        Activations& activations, Prec x,
        Prec state, Prec terminals, int agent_off,
        TrainGraph& g, Prec logstd, int* act_sizes,
        float* logps, float* new_lp, cudaStream_t stream) {
    int B = x.shape[0], TT = x.shape[1];
    Prec h = p->encoder.forward(w.encoder,
        activations.encoder, *puf_squeeze(&x, 0), stream);
    h = p->network.forward_train(w.network, *puf_unsqueeze(&h, 0, B, TT),
        state, terminals, activations.network, agent_off, stream);
    Prec dec_out = p->decoder.forward(
        w.decoder, activations.decoder, *puf_squeeze(&h, 0), stream);
    Prec dec = *puf_unsqueeze(&dec_out, 0, B, TT);
    cache_imp_and_v<<<grid_size(B * TT), BLOCK_SIZE, 0, stream>>>(
        dec, g.mb_actions.data, g.mb_logprobs.data, g.mb_action_mask.data,
        logstd, act_sizes, g.mb_imp.data, g.mb_gae_v.data, logps, new_lp);
    return dec;
}

#if defined(PUF_PPO_ZERO) && defined(PUFFER_NETHACK)
__global__ void nethack_zero_unused(float* logps,const float* actions,int A_total,int NT) {
    long i=(long)blockIdx.x*blockDim.x+threadIdx.x;if(i>=(long)NT*A_total)return;
    int sample=i/A_total,c=i%A_total;
    constexpr int widths[]=ACT_SIZES;
    int h=0,off=0;
    #pragma unroll
    for(int j=0;j<NUM_ATNS;j++) { if(c>=off)h=j;off+=widths[j]; }
    if(!nethack_head_used((int)actions[sample*NUM_ATNS],h))logps[i]=0.0f;
}
#endif
__global__ void ppo_loss_compute(
        float* __restrict__ ppo_partials,
        PPOKernelArgs a, PPOGraphArgs g) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    int tid = threadIdx.x;
    int total_elements = a.N * a.T_seq;
    float inv_NT = 1.0f / float(total_elements);

    __shared__ float block_losses[LOSS_N][PPO_THREADS];
    for (int c = 0; c < LOSS_N; c++) {
        block_losses[c][tid] = 0.0f;
    }

    if (idx < total_elements) {
        int nt = idx;
        int logits_base = nt * (a.A_total + 1);
        int at_base = nt * a.A_total;  // logits-grad + mask base (A_total cols)

        float adv_for_pg = to_float(g.advantages[nt]);
        float val = to_float(g.values[nt]);
        float ret = to_float(g.returns[nt]);
        float val_pred = to_float(a.values_pred[logits_base]);
        float ent_coef = *a.ent_coef;
        float d_entropy_term = inv_NT * (-ent_coef);
        float logratio = a.grad_values_pred[nt] - to_float(g.old_logprobs[nt]);
        float ratio = __expf(logratio);

        // Value loss + gradient: 0.5 * max((v-r)^2, (v_clip-r)^2).
        // When clipped term wins, v_clip is constant in val_pred → grad 0.
        float v_error = val_pred - val;
        float v_clipped = val + fmaxf(-a.vf_clip_coef, fminf(a.vf_clip_coef, v_error));
        float v_loss_unclipped = (val_pred - ret) * (val_pred - ret);
        float v_loss_clipped = (v_clipped - ret) * (v_clipped - ret);
        float v_loss = 0.5f * fmaxf(v_loss_unclipped, v_loss_clipped);
        float d_val_pred = (v_loss_clipped > v_loss_unclipped) ? 0.0f : (val_pred - ret);
        a.grad_values_pred[nt] = inv_NT * a.vf_coef * d_val_pred;
        float clip_lo = 1.0f - a.clip_coef;
        float clip_hi = 1.0f + a.clip_coef;
        float ratio_clipped = fmaxf(clip_lo, fminf(clip_hi, ratio));
        float wa = -adv_for_pg;
        float pg_loss1 = wa * ratio;
        float pg_loss2 = wa * ratio_clipped;
        float pg_loss = fmaxf(pg_loss1, pg_loss2);
        float d_ratio = wa * inv_NT;
        if (pg_loss2 > pg_loss1 && (ratio <= clip_lo || ratio >= clip_hi)) {
            d_ratio = 0.0f;
        }
        float d_new_logp = d_ratio * ratio;
        float total_entropy = 0.0f;

        if (a.is_continuous) {
            for (int h = 0; h < a.num_atns; ++h) {
                float mean = safe_continuous_mean(a.logits, logits_base + h);
                float c_logstd = safe_continuous_logstd(a.logstd, h);
                float c_action = finite_or_clamp(
                    g.actions[nt * a.num_atns + h], -1.0e6f, 1.0e6f);
                float lp, ent;
                ppo_continuous_head(mean, c_logstd, c_action, &lp, &ent);
                total_entropy += ent;
                float std = __expf(c_logstd);
                float var = std * std;
                float diff = c_action - mean;
                a.grad_logits[at_base + h] = d_new_logp * diff / var;
                a.grad_logstd[nt * a.num_atns + h] =
                    d_new_logp * (diff * diff / var - 1.0f) + d_entropy_term;
            }
        } else {
#ifdef PUFFER_NETHACK
            int verb = (int)g.actions[nt * a.num_atns];
            float verb_mix_scale = 1.0f;
#endif
            int logits_offset = 0;
            for (int h = 0; h < a.num_atns; ++h) {
                int A = a.act_sizes[h];
#ifdef PUFFER_NETHACK
                if (!nethack_head_used(verb, h)) {
#ifndef PUF_PPO_ZERO
                    for (int j = 0; j < A; ++j) {
                        a.grad_logits[at_base + logits_offset + j] = 0.0f;
                    }
#endif
                    logits_offset += A;
                    continue;
                }
#endif
                int act = (int)g.actions[nt * a.num_atns + h];
                float ent = 0.0f;
                for (int j = 0; j < A; ++j) {
                    float logp = a.grad_logits[at_base + logits_offset + j];
                    ent -= __expf(logp) * logp;
                }
                total_entropy += ent;
#ifdef PUFFER_NETHACK
                float d_logp = d_new_logp;
                if (h == 0) {
                    nethack_verb_train_logp(
                        a.action_mask + at_base + logits_offset, A,
                        a.grad_logits[at_base + act],
                        &verb_mix_scale);
                    d_logp *= verb_mix_scale;
                }
#else
                float d_logp = d_new_logp;
#endif
                for (int j = 0; j < A; ++j) {
                    float logp = a.grad_logits[at_base + logits_offset + j];
                    float p = __expf(logp);
                    a.grad_logits[at_base + logits_offset + j] =
                        ((j == act ? 1.0f : 0.0f) - p) * d_logp
                        + d_entropy_term * p * (-ent - logp);
                }
                logits_offset += A;
            }
        }

        float thread_loss = (pg_loss + a.vf_coef * v_loss
            - ent_coef * total_entropy) * inv_NT;

        block_losses[LOSS_PG][tid] = pg_loss * inv_NT;
        block_losses[LOSS_VF][tid] = v_loss * inv_NT;
        block_losses[LOSS_ENT][tid] = total_entropy * inv_NT;
        block_losses[LOSS_TOTAL][tid] = thread_loss;
        block_losses[LOSS_OLD_APPROX_KL][tid] = (-logratio) * inv_NT;
        block_losses[LOSS_APPROX_KL][tid] = ((ratio - 1.0f) - logratio) * inv_NT;
        block_losses[LOSS_CLIPFRAC][tid] =
            (fabsf(ratio - 1.0f) > a.clip_coef ? 1.0f : 0.0f) * inv_NT;
        block_losses[LOSS_IMP][tid] = ratio * inv_NT;
    }

    block_reduce_sum(&block_losses[0][0], &ppo_partials[blockIdx.x * LOSS_N],
        tid, PPO_THREADS, LOSS_N);
}

// Deterministic reduction of per-block PPO loss partials + count increment
__global__ void ppo_loss_reduce(
        float* __restrict__ losses_acc,
        const float* __restrict__ partials,
        int num_blocks) {
    int tid = threadIdx.x;
    float sum = 0.0f;
    for (int b = 0; b < num_blocks; b++) {
        sum += partials[b * LOSS_N + tid];
    }
    losses_acc[tid] += sum;
    if (tid == 0) {
        losses_acc[LOSS_N] += 1.0f;
    }
}

void ppo_loss_fwd_bwd(
        Prec& dec_out,    // (N, T, fused_cols) - fused logits+value from decoder
        Prec& logstd,     // continuous logstd or empty
        TrainGraph& graph,
        int* act_sizes, float* losses_acc,
        float clip_coef, float vf_clip_coef, float vf_coef, const float* ent_coef,
        PPOBufs& bufs, bool is_continuous,
        cudaStream_t stream) {
    int N = dec_out.shape[0], T = dec_out.shape[1], fused_cols = dec_out.shape[2];
    int A_total = fused_cols - 1;  // last column is value
    int total = N * T;
    int ppo_grid = (total + PPO_THREADS - 1) / PPO_THREADS;

    PPOGraphArgs graph_args = {
        .imp = graph.mb_imp.data,
        .actions = graph.mb_actions.data,
        .old_logprobs = graph.mb_logprobs.data,
        .advantages = graph.mb_advantages.data,
        .values = graph.mb_values.data,
        .returns = graph.mb_returns.data,
    };

    PPOKernelArgs args = {
        .grad_logits = bufs.grad_logits.data,
        .grad_logstd = is_continuous ? bufs.grad_logstd.data : NULL,
        .grad_values_pred = bufs.grad_values.data,
        .logits = dec_out.data,
        .logstd = is_continuous ? logstd.data : NULL,
        .values_pred = dec_out.data + A_total,
        .act_sizes = act_sizes,
        .action_mask = graph.mb_action_mask.data,
        .num_atns = NUM_ATNS,
        .clip_coef = clip_coef, .vf_clip_coef = vf_clip_coef,
        .vf_coef = vf_coef,
        .ent_coef = ent_coef,
        .T_seq = T, .A_total = A_total, .N = N,
        .is_continuous = is_continuous,
    };
#if defined(PUF_PPO_ZERO) && defined(PUFFER_NETHACK)
    nethack_zero_unused<<<grid_size((long)N*T*A_total),BLOCK_SIZE,0,stream>>>(args.grad_logits,graph_args.actions,A_total,N*T);
#endif
    ppo_loss_compute<<<ppo_grid, PPO_THREADS, 0, stream>>>(
            bufs.ppo_partials.data, args, graph_args);
    ppo_loss_reduce<<<1, LOSS_N, 0, stream>>>(
        losses_acc, bufs.ppo_partials.data, ppo_grid);
}

// Puffer advantage (GAE + V-trace ρ/c clips). One thread per row.
// 16B segment I/O (H % ADV_VEC_WIDTH == 0). Bench: tests/bench_puff_advantage.cu
constexpr int ADV_VEC_WIDTH = 16 / (int)sizeof(precision_t);

// Wide load/store of one ADV_VEC_WIDTH segment into float regs.
__device__ __forceinline__ void adv_ld(const precision_t* p, float* o) {
    if constexpr (sizeof(precision_t) == sizeof(float)) {
        float4 v = *(const float4*)p;
        o[0] = v.x; o[1] = v.y; o[2] = v.z; o[3] = v.w;
    } else {
        uint4 u = *(const uint4*)p;
        auto* b = (const __nv_bfloat16*)&u;
        #pragma unroll
        for (int i = 0; i < 8; i++) o[i] = __bfloat162float(b[i]);
    }
}
__device__ __forceinline__ void adv_st(precision_t* p, const float* o) {
    if constexpr (sizeof(precision_t) == sizeof(float)) {
        *(float4*)p = make_float4(o[0], o[1], o[2], o[3]);
    } else {
        __nv_bfloat16 b[8];
        #pragma unroll
        for (int i = 0; i < 8; i++) b[i] = __float2bfloat16(o[i]);
        *(uint4*)p = *(const uint4*)b;
    }
}

// GAE / full truncated IS (V-trace ρ/c): ρ̄ on δ, c̄ on λ product.
// Same R_{t+1},D_{t+1} indexing as classic puffer_advantage.
__global__ void puff_advantage(const precision_t* values,
        const precision_t* rewards, const precision_t* dones,
        const precision_t* importance, precision_t* advantages,
        precision_t* returns,
        float gamma, float lambda, float rho_clip, float c_clip,
        int num_steps, int horizon) {
    int row = blockIdx.x * blockDim.x + threadIdx.x;
    if (row >= num_steps) return;
    int off = row * horizon;
    float lastlam = 0.f;
    float next_v = to_float(values[off + horizon - 1]);
    float next_d = to_float(dones[off + horizon - 1]);
    float next_r = to_float(rewards[off + horizon - 1]);

    for (int seg = horizon / ADV_VEC_WIDTH - 1; seg >= 0; seg--) {
        int base = off + seg * ADV_VEC_WIDTH;
        float v[ADV_VEC_WIDTH], r[ADV_VEC_WIDTH], d[ADV_VEC_WIDTH], imp[ADV_VEC_WIDTH];
        float adv[ADV_VEC_WIDTH] = {};
        float ret[ADV_VEC_WIDTH];
        adv_ld(values + base, v);
        adv_ld(rewards + base, r);
        adv_ld(dones + base, d);
        if (importance) {
            adv_ld(importance + base, imp);
        } else {
            #pragma unroll
            for (int i = 0; i < ADV_VEC_WIDTH; i++) {
                imp[i] = 1.f;
            }
        }
        // Last index H-1 left 0. First seg starts at width-2.
        int i0 = (seg + 1 == horizon / ADV_VEC_WIDTH) ? ADV_VEC_WIDTH - 2 : ADV_VEC_WIDTH - 1;
        #pragma unroll
        for (int i = i0; i >= 0; i--) {
            float nnt = 1.f - next_d;
            float rho_t = fminf(imp[i], rho_clip);
            float c_t = fminf(imp[i], c_clip);
            float delta = rho_t * (next_r + gamma * next_v * nnt - v[i]);
            lastlam = delta + gamma * lambda * c_t * lastlam * nnt;
            adv[i] = lastlam;
            next_v = v[i]; next_d = d[i]; next_r = r[i];
        }
        #pragma unroll
        for (int i = 0; i < ADV_VEC_WIDTH; i++) {
            ret[i] = v[i] + adv[i];
        }
        adv_st(advantages + base, adv);
        adv_st(returns + base, ret);
    }
}
