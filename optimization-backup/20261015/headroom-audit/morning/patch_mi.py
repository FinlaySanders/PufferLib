"""mi: (1) the likes thresholds without the division: pctload < k <=> load * 100 < k * maxload (load >= 0, maxload >= 1, floor
division), so the search decision no longer waits on an idiv. (2) the fast turn's undirected-spell loop runs only for species with
an AT_MAGC AD_SPEL/AD_CLRC attack (new species bit SPW_CASTER); for the others the loop has no matching attack and no effect."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
p = s / 'src/monmove.c'; t = p.read_text()
old = '''            register int pctload = 0;
            if ((spw & (SPW_LIKEGOLD | SPW_LIKEGEMS | SPW_LIKEOBJS | SPW_LIKEMAGIC | SPW_THROWSROCKS))
                || !(spw & (SPW_MINDLESS | SPW_ANIMAL)))
                pctload = (curr_mon_load(mtmp) * 100) / nh_spw_maxload[ptr - mons];
            likegold = ((spw & SPW_LIKEGOLD) && pctload < 95);
            likegems = ((spw & SPW_LIKEGEMS) && pctload < 85);
            uses_items = (!(spw & (SPW_MINDLESS | SPW_ANIMAL)) && pctload < 75);
            likeobjs = ((spw & SPW_LIKEOBJS) && pctload < 75);
            likemagic = ((spw & SPW_LIKEMAGIC) && pctload < 85);
            likerock = ((spw & SPW_THROWSROCKS) && pctload < 50 && !Sokoban);'''
assert t.count(old) == 1
t = t.replace(old, '''            register int load100 = 0, ml = nh_spw_maxload[ptr - mons]; /* mi: pctload < k <=> load * 100 < k * maxload */
            if ((spw & (SPW_LIKEGOLD | SPW_LIKEGEMS | SPW_LIKEOBJS | SPW_LIKEMAGIC | SPW_THROWSROCKS))
                || !(spw & (SPW_MINDLESS | SPW_ANIMAL)))
                load100 = curr_mon_load(mtmp) * 100;
            likegold = ((spw & SPW_LIKEGOLD) && load100 < 95 * ml);
            likegems = ((spw & SPW_LIKEGEMS) && load100 < 85 * ml);
            uses_items = (!(spw & (SPW_MINDLESS | SPW_ANIMAL)) && load100 < 75 * ml);
            likeobjs = ((spw & SPW_LIKEOBJS) && load100 < 75 * ml);
            likemagic = ((spw & SPW_LIKEMAGIC) && load100 < 85 * ml);
            likerock = ((spw & SPW_THROWSROCKS) && load100 < 50 * ml && !Sokoban);''')
a = t.index('\ndochug_fast(mtmp)\n'); b = t.index('\nm_digweapon_check(')
old = '''        if (dist2(mtmp->mx, mtmp->my, u.ux, u.uy) <= 49
            && !mtmp->mspec_used) {'''
assert t[a:b].count(old) == 1
t = t[:a] + t[a:b].replace(old, '''        if (dist2(mtmp->mx, mtmp->my, u.ux, u.uy) <= 49
            && !mtmp->mspec_used && (nh_spw[mdat - mons] & SPW_CASTER)) { /* mi */''') + t[b:]
p.write_text(t)
p = s / 'include/hack.h'; t = p.read_text()
old = '#define SPW_MT2_NOFAST (1ULL << 50) /* species the monster-turn fast path leaves on the original code */\n'
assert t.count(old) == 1
t = t.replace(old, old + '#define SPW_CASTER (1ULL << 51) /* mi: an AT_MAGC attack with AD_SPEL or AD_CLRC */\n')
p.write_text(t)
p = s / 'src/mondata.c'; t = p.read_text()
old = '''        if (ranged_attk(p)) w |= SPW_RANGED;
        nh_spw[i] = w;'''
assert t.count(old) == 1
t = t.replace(old, '''        if (ranged_attk(p)) w |= SPW_RANGED;
        {
            int k;
            for (k = 0; k < NATTK; k++)
                if (p->mattk[k].aatyp == AT_MAGC && (p->mattk[k].adtyp == AD_SPEL || p->mattk[k].adtyp == AD_CLRC))
                    w |= SPW_CASTER;
        }
        nh_spw[i] = w;''')
p.write_text(t)
print('mi applied')
