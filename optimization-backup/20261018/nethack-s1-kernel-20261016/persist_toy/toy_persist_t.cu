// Toy persistent inference kernel: round-trip floor and load behaviour through pinned-memory mailboxes.
// usage: toy_persist pingpong <payload_bytes> <stages> <iters>
//        toy_persist load <payload_bytes> <stages> <blocks> <hot_games_per_worker> <step_us> <seconds> <bg_load 0/1>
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
#define MAXSTAGES 16
#define RESP 32

static double now_s() { timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
static void pin(int cpu) { cpu_set_t s; CPU_ZERO(&s); CPU_SET(cpu, &s); pthread_setaffinity_np(pthread_self(), sizeof s, &s); }

struct Shared {
    volatile int* req_seq;      // [G] host: written by CPU after the payload
    unsigned char* payload;     // [G][P] host
    volatile int* resp_seq;     // [G] host: written by GPU after the response
    unsigned char* resp;        // [G][RESP] host
    volatile int* stop;         // host
    int* done_seq;              // [G] device: last request served
    unsigned long long* stats;  // device: batches, rows
};

#ifndef NW
#define NW 8
#endif
__device__ void dummy_policy(__nv_bfloat16* x, __nv_bfloat16* y, const __nv_bfloat16* w, int stages, float* scratch) {
    int warp = threadIdx.x / 32, lane = threadIdx.x % 32;
    const int cols_per_warp = H / NW;
    for (int s = 0; s < stages; s++) {
        const __nv_bfloat16* W = w + (size_t)s * H * H;
        for (int col = warp * cols_per_warp; col < warp * cols_per_warp + cols_per_warp; col += 16) {
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
            for (int k = 0; k < H; k += 64) { /* issue 4 weight-fragment loads before the 4 mmas: memory-level parallelism */
                wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::row_major> b0, b1, b2, b3;
                wmma::load_matrix_sync(b0, W + (size_t)(k + 0) * H + col, H); wmma::load_matrix_sync(b1, W + (size_t)(k + 16) * H + col, H);
                wmma::load_matrix_sync(b2, W + (size_t)(k + 32) * H + col, H); wmma::load_matrix_sync(b3, W + (size_t)(k + 48) * H + col, H);
                wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::row_major> a;
                wmma::load_matrix_sync(a, x + k, H); wmma::mma_sync(acc, a, b0, acc);
                wmma::load_matrix_sync(a, x + k + 16, H); wmma::mma_sync(acc, a, b1, acc);
                wmma::load_matrix_sync(a, x + k + 32, H); wmma::mma_sync(acc, a, b2, acc);
                wmma::load_matrix_sync(a, x + k + 48, H); wmma::mma_sync(acc, a, b3, acc);
            }
            float* o = scratch + warp * 256; wmma::store_matrix_sync(o, acc, 16, wmma::mem_row_major); __syncwarp();
            for (int j = lane; j < 256; j += 32) y[(j / 16) * H + col + j % 16] = __float2bfloat16(fmaxf(o[j], 0.0f) * 0.05f);
            __syncwarp();
        }
        __syncthreads();
        __nv_bfloat16* t = x; x = y; y = t;
    }
}

// block b serves games g with g % nblocks == b
__global__ void __launch_bounds__(NW * 32) persist(Shared sh, const __nv_bfloat16* w, int G, int P, int stages) {
    extern __shared__ __align__(32) unsigned char smem[];
    __nv_bfloat16* x = (__nv_bfloat16*)smem; __nv_bfloat16* y = x + MB * H; float* scratch = (float*)(y + MB * H);
    __shared__ int batch[MB], bseq[MB], nb, quit;
    int mine = (G - blockIdx.x + gridDim.x - 1) / gridDim.x;
    int cursor = 0;
    for (;;) {
        if (threadIdx.x == 0) { nb = 0; quit = *sh.stop; }
        __syncthreads();
        if (quit) return;
        // scan this block's games (one PCIe read per thread per pass), collect up to MB ready requests
        for (int base = 0; base < mine && nb < MB; base += blockDim.x) {
            int i = base + threadIdx.x;
            if (i < mine) {
                int g = blockIdx.x + ((cursor + i) % mine) * gridDim.x;
                int s = sh.req_seq[g];
                if (s != sh.done_seq[g]) { int k = atomicAdd(&nb, 1); if (k < MB) { batch[k] = g; bseq[k] = s; } }
            }
            __syncthreads();
        }
        __syncthreads();
        int n = min(nb, MB);
        if (n == 0) { __nanosleep(200); continue; }
        cursor = (cursor + 37) % mine;
        __threadfence_system();
        // inputs: fold each request's payload into its row (forces the PCIe read)
        for (int r = 0; r < MB; r++) for (int c = threadIdx.x; c < H; c += blockDim.x) x[r * H + c] = __float2bfloat16(0.01f * (c % 7));
        __syncthreads();
        for (int r = 0; r < n; r++) {
            const unsigned int* p = (const unsigned int*)(sh.payload + (size_t)batch[r] * P);
            unsigned int acc = 0; for (int j = threadIdx.x; j < P / 4; j += blockDim.x) acc += ((volatile const unsigned int*)p)[j];
            if (acc) x[r * H + threadIdx.x % H] = __float2bfloat16((acc & 255) * 0.001f);
        }
        __syncthreads();
        dummy_policy(x, y, w, stages, scratch);
        __nv_bfloat16* out = (stages & 1) ? y : x;
        if (threadIdx.x < n * (RESP / 4)) {
            int r = threadIdx.x / (RESP / 4), j = threadIdx.x % (RESP / 4);
            ((volatile float*)(sh.resp + (size_t)batch[r] * RESP))[j] = __bfloat162float(out[r * H + j]);
        }
        __threadfence_system();
        __syncthreads();
        if (threadIdx.x < n) { int g = batch[threadIdx.x]; sh.done_seq[g] = bseq[threadIdx.x]; sh.resp_seq[g] = bseq[threadIdx.x]; }
        if (threadIdx.x == 0) { atomicAdd(&sh.stats[0], 1ULL); atomicAdd(&sh.stats[1], (unsigned long long)n); }
        __syncthreads();
    }
}

__global__ void bg_load(float* buf, int iters) { // training stand-in: long, full-occupancy FMA blocks
    float a = buf[threadIdx.x], b = 1.0001f;
    for (int i = 0; i < iters; i++) { a = fmaf(a, b, 0.0001f); b = fmaf(b, a, -0.0001f); }
    if (a == 12345.0f) buf[threadIdx.x] = a + b;
}

template <typename T> static T* host_mapped(size_t n, T** dev) {
    T* h; if (cudaHostAlloc((void**)&h, n * sizeof(T), cudaHostAllocMapped | cudaHostAllocPortable) != cudaSuccess) { fprintf(stderr, "hostalloc\n"); exit(1); }
    memset((void*)h, 0, n * sizeof(T)); cudaHostGetDevicePointer((void**)dev, h, 0); return h;
}

int main(int argc, char** argv) {
    if (argc < 4) { fprintf(stderr, "see header\n"); return 1; }
    const char* mode = argv[1]; int P = atoi(argv[2]); P = (P + 3) / 4 * 4; if (P < 4) P = 4; int stages = atoi(argv[3]);
    bool pp = !strcmp(mode, "pingpong");
    int blocks = pp ? 1 : atoi(argv[4]), hot = pp ? 1 : atoi(argv[5]); double step_us = pp ? 0 : atof(argv[6]), secs = pp ? 0 : atof(argv[7]); int bg = pp ? 0 : atoi(argv[8]);
    int workers = pp ? 1 : 24, G = pp ? 1 : workers * hot; long iters = pp ? atol(argv[4]) : 0;
    pin(9);
    cudaSetDevice(0); cudaFree(0);
    Shared sh, dsh; int *req_seq_d, *resp_seq_d, *stop_d; unsigned char *payload_d, *resp_d;
    sh.req_seq = host_mapped<int>(G, &req_seq_d); sh.payload = host_mapped<unsigned char>((size_t)G * P, &payload_d);
    sh.resp_seq = host_mapped<int>(G, &resp_seq_d); sh.resp = host_mapped<unsigned char>((size_t)G * RESP, &resp_d);
    sh.stop = host_mapped<int>(1, &stop_d);
    dsh.req_seq = req_seq_d; dsh.payload = payload_d; dsh.resp_seq = resp_seq_d; dsh.resp = resp_d; dsh.stop = stop_d;
    cudaMalloc(&dsh.done_seq, G * sizeof(int)); cudaMemset(dsh.done_seq, 0, G * sizeof(int));
    cudaMalloc(&dsh.stats, 2 * sizeof(unsigned long long)); cudaMemset(dsh.stats, 0, 2 * sizeof(unsigned long long));
    __nv_bfloat16* w; cudaMalloc(&w, (size_t)MAXSTAGES * H * H * sizeof(__nv_bfloat16));
    { std::vector<__nv_bfloat16> hw((size_t)MAXSTAGES * H * H); for (size_t i = 0; i < hw.size(); i++) hw[i] = __float2bfloat16(((i * 2654435761u) % 1000) * 1e-4f - 0.05f); cudaMemcpy(w, hw.data(), hw.size() * 2, cudaMemcpyHostToDevice); }
    size_t smem = 2 * MB * H * sizeof(__nv_bfloat16) + NW * 256 * sizeof(float) + 40 * 1024; // pad: one persistent block per SM
    cudaFuncSetAttribute(persist, cudaFuncAttributeMaxDynamicSharedMemorySize, (int)smem);
    int lo, hi; cudaDeviceGetStreamPriorityRange(&lo, &hi);
    cudaStream_t sp, sb; cudaStreamCreateWithPriority(&sp, cudaStreamNonBlocking, hi); cudaStreamCreateWithPriority(&sb, cudaStreamNonBlocking, lo);
    persist<<<blocks, NW * 32, smem, sp>>>(dsh, w, G, P, stages);
    if (cudaGetLastError() != cudaSuccess) { fprintf(stderr, "launch failed\n"); return 1; }
    for (int i = 0; i < 2000; i++) _mm_pause();
    std::atomic<bool> bg_run(bg != 0); std::thread bgt;
    float* bgbuf; cudaMalloc(&bgbuf, 4096 * sizeof(float)); cudaMemset(bgbuf, 0, 4096 * sizeof(float));
    std::atomic<long> bg_launches(0); double bg_t0 = now_s();
    if (bg) bgt = std::thread([&] { pin(11); cudaSetDevice(0); while (bg_run) { bg_load<<<128 * 6, 256, 0, sb>>>(bgbuf, 20000);
        cudaError_t e = cudaStreamSynchronize(sb); if (e != cudaSuccess) { fprintf(stderr, "bg error %s\n", cudaGetErrorString(e)); break; } bg_launches++; } });

    if (pp) {
        std::vector<double> lat; lat.reserve(iters);
        for (long it = 1; it <= iters; it++) {
            memset(sh.payload, (int)(it & 255), P);
            _mm_sfence(); double t0 = now_s(); sh.req_seq[0] = (int)it;
            while (sh.resp_seq[0] != (int)it) _mm_pause();
            lat.push_back((now_s() - t0) * 1e6);
        }
        std::sort(lat.begin() + iters / 10, lat.end());
        std::vector<double> l(lat.begin() + iters / 10, lat.end()); std::sort(l.begin(), l.end());
        printf("PINGPONG payload=%d stages=%d: p50 %.1f us p90 %.1f p99 %.1f min %.1f\n", P, stages, l[l.size() / 2], l[l.size() * 9 / 10], l[l.size() * 99 / 100], l[0]);
    } else {
        std::atomic<long> served(0); std::vector<std::vector<double>> lats(workers);
        double tend = now_s() + secs, tmeas = now_s() + 1.0;
        std::vector<std::thread> th;
        for (int wk = 0; wk < workers; wk++) th.emplace_back([&, wk] {
            pin(wk < 8 ? 2 * wk : 16 + wk - 8);
            std::vector<double> sent(hot, 0); std::vector<int> seq(hot, 0); auto& L = lats[wk]; L.reserve(1 << 20);
            unsigned long long cyc = (unsigned long long)(step_us * 3000.0); // ~3 GHz TSC
            for (int k = 0; k < hot; k++) { int g = wk * hot + k; seq[k] = 1; memset(sh.payload + (size_t)g * P, k, P); _mm_sfence(); sent[k] = now_s(); sh.req_seq[g] = 1; }
            long mine = 0;
            while (now_s() < tend) {
                bool any = false;
                for (int k = 0; k < hot; k++) {
                    int g = wk * hot + k;
                    if (sh.resp_seq[g] != seq[k]) continue;
                    any = true; double t = now_s(); if (t > tmeas) { L.push_back((t - sent[k]) * 1e6); mine++; }
                    unsigned long long s0 = __rdtsc(); while (__rdtsc() - s0 < cyc) _mm_pause();   // the env step
                    unsigned char* p = sh.payload + (size_t)g * P; for (int j = 0; j < P; j += 64) p[j] = (unsigned char)(seq[k] + j);
                    _mm_sfence(); seq[k]++; sent[k] = now_s(); sh.req_seq[g] = seq[k];
                }
                if (!any) _mm_pause();
            }
            served += mine;
        });
        for (auto& t : th) t.join();
        double meas = secs - 1.0;
        std::vector<double> all; for (auto& L : lats) all.insert(all.end(), L.begin(), L.end()); std::sort(all.begin(), all.end());
        unsigned long long st[2]; *sh.stop = 1; bg_run = false; if (bg) bgt.join(); cudaDeviceSynchronize(); cudaMemcpy(st, dsh.stats, sizeof st, cudaMemcpyDeviceToHost);
        if (bg) printf("BG launches %ld in %.1f s (%.0f us each incl. sync)\n", bg_launches.load(), now_s() - bg_t0, 1e6 * (now_s() - bg_t0) / std::max(1L, bg_launches.load()));
        double rate = served / meas, ideal = workers / (step_us * 1e-6);
        printf("LOAD payload=%d stages=%d blocks=%d hot=%d step=%.0fus bg=%d: %.0fK req/s (ideal %.0fK, %.0f%%) latency p50 %.1f p90 %.1f p99 %.1f us, mean batch %.1f\n",
            P, stages, blocks, hot, step_us, bg, rate / 1e3, ideal / 1e3, 100 * rate / ideal, all[all.size() / 2], all[all.size() * 9 / 10], all[all.size() * 99 / 100], st[1] / (double)std::max(1ULL, st[0]));
        return 0;
    }
    *sh.stop = 1; bg_run = false; if (bg) bgt.join(); cudaDeviceSynchronize();
    return 0;
}
