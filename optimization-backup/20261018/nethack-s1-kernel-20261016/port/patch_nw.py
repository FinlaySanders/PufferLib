"""nw: nle_weight()'s per-item body (once per step, cold branches: coin / corpse / name known / partly eaten) as selects over
pure lookups: the public type, the corpse weight and the coin weight are computed for every item and the right one is kept;
base / 2 == base >> 1 for the non-negative weights."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/nle.c'; t = p.read_text()
old = "        for (otmp = invent; otmp; otmp = otmp->nobj) {\n            long q = otmp->quan, base;\n            if (otmp->oclass == COIN_CLASS) { w += (q + 50L) / 100L; continue; }\n            if (otmp->otyp == CORPSE && otmp->corpsenm >= 0) base = mons[otmp->corpsenm].cwt;\n            else {\n                /* Public pricing (2026-09-12): the true type only while its name is displayed\n                   (doname's dknown && oc_name_known); otherwise the appearance's canonical type,\n                   the same object the inventory glyph shows.  Pricing every item by otyp leaked\n                   the identity of unidentified boots, gloves, helmets and gray stones. */\n                int typ = (otmp->dknown && objects[otmp->otyp].oc_name_known)\n                              ? otmp->otyp\n                              : glyph_to_obj(nle_shuffled_glyph_c(GLYPH_OBJ_OFF + otmp->otyp));\n                base = object_defaults[typ].oc_weight;\n            }\n            base *= q;\n            if (otmp->oeaten) base /= 2;\n            w += base;\n        }\n"
assert old.startswith('        for (otmp = invent; otmp; otmp = otmp->nobj) {') and t.count(old) == 1
new = '''        for (otmp = invent; otmp; otmp = otmp->nobj) { /* nw */
            long q = otmp->quan, base, cw = (q + 50L) / 100L;
            int ot = otmp->otyp, cn = otmp->corpsenm;
            int pub = glyph_to_obj(nle_shuffled_glyph_c(GLYPH_OBJ_OFF + ot));
            int known = (int) otmp->dknown & (int) objects[ot].oc_name_known;
            int typ = known ? ot : pub;
            int corpse = (ot == CORPSE) & (cn >= 0);
            long cwt = (long) mons[corpse ? cn : 0].cwt, owt = (long) object_defaults[typ].oc_weight;
            base = (corpse ? cwt : owt) * q;
            base >>= (otmp->oeaten != 0);
            w += (otmp->oclass == COIN_CLASS) ? cw : base;
        }
'''
t = t.replace(old, new)
p.write_text(t)
print('nw applied')
