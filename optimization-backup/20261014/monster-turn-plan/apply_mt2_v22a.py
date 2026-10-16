"""v2.2a = waste census item 1: dmonsfree returns at once when no monster is pending purge.
Exactness: m_detach() is the only writer that marks a monster for removal (mhp = 0, purge_monsters++), and every guard release
(restfakecorr -> mongone, grddead -> mondead) reaches m_detach. So purge_monsters == 0 means no DEADMONSTER && !isgd monster is in fmon,
the walk would free nothing, count == purge_monsters == 0 and no impossible() fires; the only remaining write is purge_monsters = 0,
which already holds. CG builds keep the walk as an oracle (DMONSFREE_ORACLE)."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
p = src / 'src/mon.c'; t = p.read_text()
old = "    char buf[QBUFSZ];\n\n    buf[0] = '\\0';\n    for (mtmp = &fmon; *mtmp;) {\n        freetmp = *mtmp;\n"
assert t.count(old) == 1
new = """    char buf[QBUFSZ];

    if (!iflags.purge_monsters) { /* v2.2a: nothing pending, the walk would free nothing */
#ifdef NH_MT2_CG
        for (freetmp = fmon; freetmp; freetmp = freetmp->nmon)
            if (DEADMONSTER(freetmp) && !freetmp->isgd) fprintf(stderr, "DMONSFREE_ORACLE pending 0 but %s is dead\\n", freetmp->data->mname);
#endif
        return;
    }
    buf[0] = '\\0';
    for (mtmp = &fmon; *mtmp;) {
        freetmp = *mtmp;
"""
p.write_text(t.replace(old, new)); print('v2.2a applied')
