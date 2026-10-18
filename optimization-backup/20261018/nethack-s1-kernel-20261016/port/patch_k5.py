"""k5 (front end, decode): (1) m_move_fast()'s object-search loops read otyp once into a 32-bit register (an empty asm keeps
GCC from folding it back into 16-bit memory compares, whose 16-bit immediates stall the decoder on a length-changing prefix:
decode.lcp was 2.45% of P-core cycles, a third of it in m_move_fast); (2) index(practical|magical|indigestion, oclass) in those
loops becomes a bit test on the same class sets, the string terminator included (strchr matches '\\0'); (3) fill_obs() builds
the true-type glyph in 32-bit arithmetic (GCC had narrowed it to 16-bit ops with 16-bit immediates)."""
import sys, re
from pathlib import Path
s = Path(sys.argv[1])
p = s / 'src/monmove.c'; t = p.read_text()
old = 'static NEARDATA const char gem_class[] = { GEM_CLASS, 0 };\n'
assert t.count(old) == 1
t = t.replace(old, old + '''/* k5: the class lists above as bit sets (bit 0: strchr() also finds the terminator) */
#define NH_CLSBIT(c) (1UL << (c))
#define NH_PRACTICAL_M (1UL | NH_CLSBIT(WEAPON_CLASS) | NH_CLSBIT(ARMOR_CLASS) | NH_CLSBIT(GEM_CLASS) | NH_CLSBIT(FOOD_CLASS))
#define NH_MAGICAL_M (1UL | NH_CLSBIT(AMULET_CLASS) | NH_CLSBIT(POTION_CLASS) | NH_CLSBIT(SCROLL_CLASS) | NH_CLSBIT(WAND_CLASS) \\
                      | NH_CLSBIT(RING_CLASS) | NH_CLSBIT(SPBOOK_CLASS))
#define NH_INDIGESTION_M (1UL | NH_CLSBIT(BALL_CLASS) | NH_CLSBIT(ROCK_CLASS))
#define NH_CLS_IN(m, c) (((unsigned) (c) < 64U) && (((m) >> (unsigned) (c)) & 1UL))
''')
a = t.index('\nm_move_fast(mtmp)\n'); a = t.index(' look_for_obj:', a); b = t.index('/* can_tunnel: excluded */', a)
seg = t[a:b]
assert seg.count('MT2C(C_SEARCHOBJ);') == 2
seg = seg.replace('index(practical, otmp->oclass)', 'NH_CLS_IN(NH_PRACTICAL_M, otmp->oclass)')
seg = seg.replace('index(magical, otmp->oclass)', 'NH_CLS_IN(NH_MAGICAL_M, otmp->oclass)')
seg = seg.replace('index(indigestion, otmp->oclass)', 'NH_CLS_IN(NH_INDIGESTION_M, otmp->oclass)')
n = seg.count('otmp->otyp')
seg = seg.replace('otmp->otyp', 'nh_ot')
seg = seg.replace('MT2C(C_SEARCHOBJ);', 'int nh_ot = otmp->otyp; /* k5 */\n                __asm__("" : "+r"(nh_ot));\n                MT2C(C_SEARCHOBJ);')
assert 'index(' not in seg.replace('NH_CLS_IN', ''), 'index left'
t = t[:a] + seg + t[b:]
p.write_text(t)
q = s / 'win/rl/winrl.cc'; u = q.read_text()
old = '''            int tm = -((int) otmp->dknown & (int) objects[otmp->otyp].oc_name_known); /* v2.3d: select without a branch */
            obs->inv_true_glyphs[i] = ((GLYPH_OBJ_OFF + otmp->otyp) & tm) | (NO_GLYPH & ~tm);'''
assert u.count(old) == 1
u = u.replace(old, '''            int tm = -((int) otmp->dknown & (int) objects[otmp->otyp].oc_name_known); /* v2.3d: select without a branch */
            int tg = ((GLYPH_OBJ_OFF + otmp->otyp) & tm) | (NO_GLYPH & ~tm);
            __asm__("" : "+r"(tg)); /* k5: full-width arithmetic, no 16-bit immediates */
            obs->inv_true_glyphs[i] = tg;''')
q.write_text(u)
print('k5 applied (%d otyp uses)' % n)
