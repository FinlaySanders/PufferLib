#ifdef PUFFER_NETHACK
__global__ void sample_logits_heads(Prec dec_out, Prec logstd, int* act_sizes,
        float* actions, float* env_actions, precision_t* logprobs,
        precision_t* value_out, curandStatePhilox4_32_10_t* rng_states,
        precision_t* action_mask, int mask_stride, const int* row_valid
#ifdef NETHACK_IDENTIFY_HEAD
        , float* identify_logprobs
#endif
        ) {
    static_assert(NUM_ATNS <= 32, "one lane per action head");
    if (row_valid && row_valid[blockIdx.x] < 0) return; /* padded scheduler row */
    int idx = blockIdx.x, h = threadIdx.x;
    __shared__ float uniforms[NUM_ATNS], head_lp[NUM_ATNS];
    __shared__ int chosen[NUM_ATNS];
    if (h == 0) {
        curandStatePhilox4_32_10_t state = rng_states[idx];
        for (int j = 0; j < NUM_ATNS; j++) uniforms[j] = curand_uniform(&state);
        rng_states[idx] = state;
    }
    __syncthreads();
    if (h < NUM_ATNS) {
        int off = 0;
        for (int j = 0; j < h; j++) off += act_sizes[j];
        int A = act_sizes[h], base = idx * dec_out.shape[1], mb = idx * mask_stride;
        float cache[PPO_MAX_HEAD_A];
        float lse = ppo_discrete_logsumexp(dec_out.data, base, off, A, action_mask, mb, cache);
        float inv_K = 0.0f;
        float eps = h == 0 ? nethack_verb_eps_load(action_mask + mb + off, A, &inv_K) : 0.0f;
        float cumsum = 0.0f;
        int sampled = A - 1;
        for (int a = 0; a < A; a++) {
            if (eps > 0.0f) cumsum += nethack_verb_eps_mix(expf(cache[a] - lse), action_mask[mb + off + a], eps, inv_K);
            else cumsum += expf(cache[a] - lse);
            if (uniforms[h] < cumsum) { sampled = a; break; }
        }
        if (sampled == A - 1) {
            for (int a = A - 1; a >= 0; a--) {
                if (to_float(action_mask[mb + off + a]) != 0.0f) { sampled = a; break; }
            }
        }
        chosen[h] = sampled;
        actions[idx * NUM_ATNS + h] = (float)sampled;
        env_actions[idx * NUM_ATNS + h] = (float)sampled;
        head_lp[h] = eps > 0.0f ? logf((1.0f - eps) * expf(cache[sampled] - lse) + eps * inv_K) : cache[sampled] - lse;
    }
    __syncthreads();
    if (h == 0) {
        float total = 0.0f;
        #ifdef NETHACK_IDENTIFY_HEAD
        float identify_lp = 0.0f;
#endif
        for (int j = 0; j < NUM_ATNS; j++) if (nethack_head_used(chosen[0], j)) {
#ifdef NETHACK_IDENTIFY_HEAD
            if (j == NETHACK_IDENTIFY_HEAD) { identify_lp = head_lp[j]; continue; }
#endif
            total += head_lp[j];
        }
#ifdef NETHACK_IDENTIFY_HEAD
        identify_logprobs[2 * idx] = total;
        identify_logprobs[2 * idx + 1] = identify_lp;
#endif
        logprobs[idx] = from_float(total);
        value_out[idx] = dec_out.data[idx * dec_out.shape[1] + dec_out.shape[1] - 1];
    }
}
#ifndef NETHACK_IDENTIFY_HEAD
constexpr int nh_sp_total() { constexpr int s[] = ACT_SIZES; int t = 0; for (int i = 0; i < NUM_ATNS; i++) t += s[i]; return t; }
constexpr int NH_SP_TOTAL = nh_sp_total();
/* NH_SAMPLER_PAR: sample_logits_heads with the row staged in shared memory by the whole warp and the cumsum pass's exps computed in
   parallel; every float op and every serial sum is the original's, in the original order. */
__global__ void sample_logits_heads_par(Prec dec_out, Prec logstd, int* act_sizes,
        float* actions, float* env_actions, precision_t* logprobs,
        precision_t* value_out, curandStatePhilox4_32_10_t* rng_states,
        precision_t* action_mask, int mask_stride, const int* row_valid) {
    if (row_valid && row_valid[blockIdx.x] < 0) return;
    int idx = blockIdx.x, h = threadIdx.x;
    __shared__ float lgm[NH_SP_TOTAL], pm[NH_SP_TOTAL], lse_s[NUM_ATNS], uniforms[NUM_ATNS], head_lp[NUM_ATNS];
    __shared__ int chosen[NUM_ATNS], offs[NUM_ATNS + 1];
    __shared__ float eps_s, invk_s;
    int base = idx * dec_out.shape[1], mb = idx * mask_stride;
    if (h == 0) {
        curandStatePhilox4_32_10_t state = rng_states[idx];
        for (int j = 0; j < NUM_ATNS; j++) uniforms[j] = curand_uniform(&state);
        rng_states[idx] = state;
        offs[0] = 0; for (int j = 0; j < NUM_ATNS; j++) offs[j + 1] = offs[j] + act_sizes[j];
        if (offs[NUM_ATNS] != NH_SP_TOTAL) __trap();
    }
    for (int j = h; j < NH_SP_TOTAL; j += 32) {
        float l = to_float(dec_out.data[base + j]);
        if (to_float(action_mask[mb + j]) == 0.0f) l = -1e4f;
        lgm[j] = l;
    }
    __syncthreads();
    int off = 0, A = 0;
    if (h < NUM_ATNS) {
        off = offs[h]; A = offs[h + 1] - off;
        float max_logit = -INFINITY, sum = 0.0f;
        for (int a = 0; a < A; ++a) {
            float l = lgm[off + a];
            if (l > max_logit) { sum *= __expf(max_logit - l); max_logit = l; }
            sum += __expf(l - max_logit);
        }
        lse_s[h] = max_logit + __logf(sum);
        if (h == 0) { float ik = 0.0f; eps_s = nethack_verb_eps_load(action_mask + mb + off, A, &ik); invk_s = ik; }
    }
    __syncthreads();
    for (int hh = 0; hh < NUM_ATNS; hh++) {
        int o = offs[hh], n = offs[hh + 1] - o; float L = lse_s[hh]; bool mix = hh == 0 && eps_s > 0.0f;
        for (int a = h; a < n; a += 32)
            pm[o + a] = mix ? nethack_verb_eps_mix(expf(lgm[o + a] - L), action_mask[mb + o + a], eps_s, invk_s) : expf(lgm[o + a] - L);
    }
    __syncthreads();
    if (h < NUM_ATNS) {
        float lse = lse_s[h], eps = h == 0 ? eps_s : 0.0f, inv_K = h == 0 ? invk_s : 0.0f;
        float cumsum = 0.0f;
        int sampled = A - 1;
        for (int a = 0; a < A; a++) {
            cumsum += pm[off + a];
            if (uniforms[h] < cumsum) { sampled = a; break; }
        }
        if (sampled == A - 1) {
            for (int a = A - 1; a >= 0; a--) {
                if (to_float(action_mask[mb + off + a]) != 0.0f) { sampled = a; break; }
            }
        }
        chosen[h] = sampled;
        actions[idx * NUM_ATNS + h] = (float)sampled;
        env_actions[idx * NUM_ATNS + h] = (float)sampled;
        head_lp[h] = eps > 0.0f ? logf((1.0f - eps) * expf(lgm[off + sampled] - lse) + eps * inv_K) : lgm[off + sampled] - lse;
    }
    __syncthreads();
    if (h == 0) {
        float total = 0.0f;
        for (int j = 0; j < NUM_ATNS; j++) if (nethack_head_used(chosen[0], j)) total += head_lp[j];
        logprobs[idx] = from_float(total);
        value_out[idx] = dec_out.data[idx * dec_out.shape[1] + dec_out.shape[1] - 1];
    }
}
#define NH_HAVE_SAMPLER_PAR 1
#endif
#endif
