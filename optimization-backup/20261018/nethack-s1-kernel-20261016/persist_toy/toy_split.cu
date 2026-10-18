// One micro-batch split across G cooperating persistent blocks (tensor-parallel layers, L2 barrier per layer).
// usage: toy_split pingpong <G> <stages> <iters> [compute 0/1]
//        toy_split load <G> <pipelines> <stages> <hot> <step_us> <seconds> <bg>
#include <cuda_runtime.h>
#include <mma.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <thread>
#include <atomic>
#include <algorithm>
#include <pthread.h>
#include <x86intrin.h>
#include <time.h>
using namespace nvcuda;

#define H 256
#define MB 16
#define NWARP 16
#define P 384
#define RESP 32

static double now_s() { timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
static void pin(int cpu) { cpu_set_t s; CPU_ZERO(&s); CPU_SET(cpu, &s); pthread_setaffinity_np(pthread_self(), sizeof s, &s); }

struct Shared {
    volatile int* req_seq; unsigned char* payload; volatile int* resp_seq; unsigned char* resp; volatile int* stop;
    int* done_seq; __nv_bfloat16* act; unsigned int* bar; int* bat; unsigned long long* stats;
};

// barrier among the G blocks of one pipeline: bar[0] = arrivals, bar[1] = generation
__device__ __forceinline__ void pipe_barrier(unsigned int* bar, int G) {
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

// pipeline p = blockIdx.x / G serves games g with g % pipelines == p; rank = blockIdx.x % G computes columns [rank * H/G, (rank+1) * H/G)
__global__ void __launch_bounds__(NWARP * 32) persist(Shared sh, const __nv_bfloat16* w, int G, int pipes, int ngames, int stages, int compute) {
    __shared__ __align__(32) __nv_bfloat16 xs[MB * H];
    __shared__ __align__(32) float part[NWARP][256];
    __shared__ int batch[MB], bseq[MB], nb, quit;
    int pipe = blockIdx.x / G, rank = blockIdx.x % G, warp = threadIdx.x / 32, lane = threadIdx.x % 32;
    unsigned int* bar = sh.bar + pipe * 64; __nv_bfloat16* act = sh.act + (size_t)pipe * 2 * MB * H; int* bat = sh.bat + pipe * 64;
    int mine = (ngames - pipe + pipes - 1) / pipes;
    int cols = H / G, frags = cols / 16, chunks = NWARP / frags, kper = H / chunks;
    for (;;) {
        // rank 0 forms the batch, publishes it to the pipeline
        if (rank == 0) {
            if (threadIdx.x == 0) { nb = 0; quit = *sh.stop; }
            __syncthreads();
            if (!quit) for (int i = threadIdx.x; i < mine; i += blockDim.x) {
                int g = pipe + i * pipes; int s = sh.req_seq[g];
                if (s != sh.done_seq[g]) { int k = atomicAdd(&nb, 1); if (k < MB) { batch[k] = g; bseq[k] = s; } }
            }
            __syncthreads();
            int n = quit ? -1 : min(nb, MB);
            if (n == 0) { __nanosleep(100); continue; }
            if (threadIdx.x == 0) { bat[0] = n; for (int r = 0; r < max(n, 0); r++) { bat[1 + r] = batch[r]; bat[17 + r] = bseq[r]; } }
            __threadfence_system();
            // payload -> activations (rows >= n are zero)
            for (int r = 0; r < MB; r++) for (int c = threadIdx.x; c < H; c += blockDim.x) {
                float v = 0.0f;
                if (r < n && c < P / 4) v = (float)(((volatile const unsigned int*)(sh.payload + (size_t)batch[r] * P))[c] & 255) * 0.001f;
                act[r * H + c] = __float2bfloat16(v);
            }
        }
        pipe_barrier(bar, G);
        int n = bat[0];
        if (n < 0) return;
        for (int s = 0; s < stages; s++) {
            const __nv_bfloat16* X = act + (s & 1) * MB * H; __nv_bfloat16* Y = act + ((s + 1) & 1) * MB * H;
            if (compute) {
                for (int i = threadIdx.x; i < MB * H / 8; i += blockDim.x) ((uint4*)xs)[i] = ((const uint4*)X)[i];
                __syncthreads();
                int f = warp % frags, ch = warp / frags, col = rank * cols + f * 16;
                const __nv_bfloat16* W = w + (size_t)s * H * H;
                wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
                for (int k = ch * kper; k < ch * kper + kper; k += 16) {
                    wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::row_major> a;
                    wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::row_major> b;
                    wmma::load_matrix_sync(a, xs + k, H); wmma::load_matrix_sync(b, W + (size_t)k * H + col, H);
                    wmma::mma_sync(acc, a, b, acc);
                }
                wmma::store_matrix_sync(part[warp], acc, 16, wmma::mem_row_major);
                __syncthreads();
                for (int j = threadIdx.x; j < MB * cols; j += blockDim.x) {
                    int r = j / cols, c = j % cols, ff = c / 16; float v = 0.0f;
                    for (int q = 0; q < chunks; q++) v += part[q * frags + ff][r * 16 + c % 16];
                    Y[r * H + rank * cols + c] = __float2bfloat16(fmaxf(v, 0.0f) * 0.05f);
                }
            }
            pipe_barrier(bar, G);
        }
        if (rank == 0) {
            const __nv_bfloat16* out = act + (stages & 1) * MB * H;
            if (threadIdx.x < n * (RESP / 4)) { int r = threadIdx.x / (RESP / 4), j = threadIdx.x % (RESP / 4); ((volatile float*)(sh.resp + (size_t)bat[1 + r] * RESP))[j] = __bfloat162float(out[r * H + j]); }
            __threadfence_system(); __syncthreads();
            if (threadIdx.x < n) { int g = bat[1 + threadIdx.x]; sh.done_seq[g] = bat[17 + threadIdx.x]; sh.resp_seq[g] = bat[17 + threadIdx.x]; }
            if (threadIdx.x == 0) { atomicAdd(&sh.stats[0], 1ULL); atomicAdd(&sh.stats[1], (unsigned long long)n); }
            __syncthreads();
        }
        pipe_barrier(bar, G); /* batch slots are reused by the next round */
    }
}

__global__ void bg_load(float* buf, int iters) {
    float a = buf[threadIdx.x], b = 1.0001f;
    for (int i = 0; i < iters; i++) { a = fmaf(a, b, 0.0001f); b = fmaf(b, a, -0.0001f); }
    if (a == 12345.0f) buf[threadIdx.x] = a + b;
}

template <typename T> static T* host_mapped(size_t n, T** dev) {
    T* h; if (cudaHostAlloc((void**)&h, n * sizeof(T), cudaHostAllocMapped | cudaHostAllocPortable) != cudaSuccess) { fprintf(stderr, "hostalloc\n"); exit(1); }
    memset((void*)h, 0, n * sizeof(T)); cudaHostGetDevicePointer((void**)dev, h, 0); return h;
}

int main(int argc, char** argv) {
    bool pp = !strcmp(argv[1], "pingpong");
    int G = atoi(argv[2]), pipes = pp ? 1 : atoi(argv[3]), stages = pp ? atoi(argv[3]) : atoi(argv[4]);
    long iters = pp ? atol(argv[4]) : 0; int compute = pp ? (argc > 5 ? atoi(argv[5]) : 1) : 1;
    int hot = pp ? 1 : atoi(argv[5]); double step_us = pp ? 0 : atof(argv[6]), secs = pp ? 0 : atof(argv[7]); int bg = pp ? 0 : atoi(argv[8]);
    int workers = pp ? 1 : 24, ngames = pp ? 1 : workers * hot;
    pin(9); cudaSetDevice(0); cudaFree(0);
    Shared sh, d; int *a, *b, *c; unsigned char *pl, *rs;
    sh.req_seq = host_mapped<int>(ngames, &a); sh.payload = host_mapped<unsigned char>((size_t)ngames * P, &pl);
    sh.resp_seq = host_mapped<int>(ngames, &b); sh.resp = host_mapped<unsigned char>((size_t)ngames * RESP, &rs); sh.stop = host_mapped<int>(1, &c);
    d.req_seq = a; d.payload = pl; d.resp_seq = b; d.resp = rs; d.stop = c;
    cudaMalloc(&d.done_seq, ngames * 4); cudaMemset(d.done_seq, 0, ngames * 4);
    cudaMalloc(&d.act, (size_t)pipes * 2 * MB * H * 2); cudaMemset(d.act, 0, (size_t)pipes * 2 * MB * H * 2);
    cudaMalloc(&d.bar, pipes * 64 * 4); cudaMemset(d.bar, 0, pipes * 64 * 4); cudaMalloc(&d.bat, pipes * 64 * 4); cudaMemset(d.bat, 0, pipes * 64 * 4);
    cudaMalloc(&d.stats, 16); cudaMemset(d.stats, 0, 16);
    __nv_bfloat16* w; cudaMalloc(&w, (size_t)16 * H * H * 2);
    { std::vector<__nv_bfloat16> hw((size_t)16 * H * H); for (size_t i = 0; i < hw.size(); i++) hw[i] = __float2bfloat16(((i * 2654435761u) % 1000) * 1e-4f - 0.05f); cudaMemcpy(w, hw.data(), hw.size() * 2, cudaMemcpyHostToDevice); }
    int lo, hi; cudaDeviceGetStreamPriorityRange(&lo, &hi);
    cudaStream_t sp, sb; cudaStreamCreateWithPriority(&sp, cudaStreamNonBlocking, hi); cudaStreamCreateWithPriority(&sb, cudaStreamNonBlocking, lo);
    persist<<<G * pipes, NWARP * 32, 0, sp>>>(d, w, G, pipes, ngames, stages, compute);
    if (cudaGetLastError() != cudaSuccess) { fprintf(stderr, "launch failed\n"); return 1; }
    std::atomic<bool> bg_run(bg != 0); std::thread bgt; float* bgbuf; cudaMalloc(&bgbuf, 4096 * 4); cudaMemset(bgbuf, 0, 4096 * 4);
    if (bg) bgt = std::thread([&] { pin(11); cudaSetDevice(0); while (bg_run) { bg_load<<<768, 256, 0, sb>>>(bgbuf, 20000); cudaStreamSynchronize(sb); } });
    if (pp) {
        std::vector<double> lat;
        for (long it = 1; it <= iters; it++) {
            memset(sh.payload, (int)(it & 255), P); _mm_sfence(); double t0 = now_s(); sh.req_seq[0] = (int)it;
            while (sh.resp_seq[0] != (int)it) _mm_pause();
            if (it > iters / 10) lat.push_back((now_s() - t0) * 1e6);
        }
        std::sort(lat.begin(), lat.end());
        printf("SPLIT pingpong G=%d stages=%d compute=%d: p50 %.1f us p90 %.1f p99 %.1f\n", G, stages, compute, lat[lat.size() / 2], lat[lat.size() * 9 / 10], lat[lat.size() * 99 / 100]);
    } else {
        std::atomic<long> served(0); std::vector<std::vector<double>> lats(workers); double tend = now_s() + secs, tmeas = now_s() + 1.0;
        std::vector<std::thread> th;
        for (int wk = 0; wk < workers; wk++) th.emplace_back([&, wk] {
            pin(wk < 8 ? 2 * wk : 16 + wk - 8);
            std::vector<double> sent(hot); std::vector<int> seq(hot, 1); auto& L = lats[wk]; unsigned long long cyc = (unsigned long long)(step_us * 3000.0); long m = 0;
            for (int k = 0; k < hot; k++) { int g = wk * hot + k; _mm_sfence(); sent[k] = now_s(); sh.req_seq[g] = 1; }
            while (now_s() < tend) {
                bool any = false;
                for (int k = 0; k < hot; k++) {
                    int g = wk * hot + k; if (sh.resp_seq[g] != seq[k]) continue;
                    any = true; double t = now_s(); if (t > tmeas) { L.push_back((t - sent[k]) * 1e6); m++; }
                    unsigned long long s0 = __rdtsc(); while (__rdtsc() - s0 < cyc) _mm_pause();
                    unsigned char* p = sh.payload + (size_t)g * P; for (int j = 0; j < P; j += 64) p[j] = (unsigned char)(seq[k] + j);
                    _mm_sfence(); seq[k]++; sent[k] = now_s(); sh.req_seq[g] = seq[k];
                }
                if (!any) _mm_pause();
            }
            served += m;
        });
        for (auto& t : th) t.join();
        std::vector<double> all; for (auto& L : lats) all.insert(all.end(), L.begin(), L.end()); std::sort(all.begin(), all.end());
        *sh.stop = 1; bg_run = false; if (bg) bgt.join(); cudaDeviceSynchronize(); unsigned long long st[2]; cudaMemcpy(st, d.stats, 16, cudaMemcpyDeviceToHost);
        double rate = served / (secs - 1.0), ideal = workers / (step_us * 1e-6);
        printf("SPLIT load G=%d pipes=%d stages=%d hot=%d step=%.0f bg=%d: %.0fK req/s (%.0f%% of %.0fK) latency p50 %.1f p90 %.1f p99 %.1f us, mean batch %.1f\n",
            G, pipes, stages, hot, step_us, bg, rate / 1e3, 100 * rate / ideal, ideal / 1e3, all[all.size() / 2], all[all.size() * 9 / 10], all[all.size() * 99 / 100], st[1] / (double)std::max(1ULL, st[0]));
        return 0;
    }
    *sh.stop = 1; bg_run = false; if (bg) bgt.join(); cudaDeviceSynchronize();
    return 0;
}
