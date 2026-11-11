#pragma once
/* NH_DEC_IN_SAMPLER: the decoder's assemble step (lin rows | slot logits | dir rows | spell dots | value -> one bf16 row) folded into the
   sampler's staging loads; same arithmetic and rounding as nh_dec_assemble_kernel, one graph node fewer */
struct NhDecSrc { const precision_t *tmp, *slot, *q, *spk; int actions, slot_od, spell_base, spell_slots, dec_pad, dec_lin, qheads, heads, inv_hid, spkey, od1; };
__device__ __forceinline__ float nh_dec_val(const NhDecSrc& s, int b, int c) {
    float v;
    if (c < s.actions) v = to_float(s.tmp[(long)b * s.dec_pad + c]);
    else if (c < s.actions + s.slot_od) v = to_float(s.slot[(long)b * s.slot_od + (c - s.actions)]);
    else if (c < s.spell_base) v = to_float(s.tmp[(long)b * s.dec_pad + s.actions + (c - s.actions - s.slot_od)]);
    else if (c < s.spell_base + s.spell_slots) {
        int sl = c - s.spell_base;
        const precision_t* qs = s.q + ((long)b * s.qheads + s.heads) * s.inv_hid;
        const precision_t* ks = s.spk + ((long)b * s.spell_slots + sl) * s.spkey;
        float dot = 0.0f;
        for (int k = 0; k < s.spkey; k++) dot += to_float(qs[k]) * to_float(ks[k]);
        v = dot * 0.25f;
    } else v = to_float(s.tmp[(long)b * s.dec_pad + s.dec_lin - 1]);
    return to_float(from_float(v));
}
