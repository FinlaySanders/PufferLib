/* Own tile GEMMs for the learner: row-major D[M,N] = alpha * op(A)[M,K] op(B)[K,N] + beta * C (+ bias, relu). bf16 in/out, fp32 accumulate.
   opa/opb as cublasGemmExDense: 0 = operand stored [rows,K] row-major (N), 1 = stored transposed (T). CUTLASS mainloops live in tile_gemm.cu.
   PUF_TILES=0 disables (callers fall back to cuBLAS), PUF_TILE_SYM=0 turns the symmetric (triangle) Muon schedule off (default on),
   PUF_TILE_LOG=1 logs one line per new shape, PUF_TILE_PICK="opa,opb,M,N,K:tile,splits;..." pins, PUF_TILE_MAXK caps K per CTA. */
#pragma once
#include <cuda_runtime.h>
namespace tiles {
struct Op {
    int opa, opb, M, N, K;
    const void* A; int lda; const void* B; int ldb;
    const void* C; int ldc; void* D; int ldd;
    float alpha, beta;
    const void* bias; bool relu;
    int cf32; /* 1: C and D are fp32 (ld in floats), 16-byte aligned; (1,0) layout only */
    int sym; /* 1: square (0,0) product the caller knows is symmetric (commuting symmetric factors): triangle schedule + mirror */
};
void init();
void set_sym(int on); /* symmetric products (A == B, M == N) on the upper-triangle tiles + mirror; default from PUF_TILE_SYM */
bool enabled();
bool gemm(const Op& op, cudaStream_t stream);
void plan_rows(int m); /* > 0: pick the tile plan as if the GEMM had m rows (row slices of one GEMM keep its plan, so its arithmetic); 0 = op.M */
}
