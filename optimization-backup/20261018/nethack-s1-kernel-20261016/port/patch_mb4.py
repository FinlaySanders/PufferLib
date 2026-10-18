"""mb4: door rules of the movement window as masks, and the leprechaun test as one branch.
 dr: at most one door candidate (and at most one diagonal door candidate) is the common case: its door flags are read without a
 branch on the door's presence (an absent door reads the origin cell and masks to nothing); two door candidates, a locked door
 and the Rogue level (nh_rogue_lev, recomputed at each movemon() pass like nh_any_worm) keep the original loops.
 lep: the leprechaun condition laundered through an empty asm so the compiler keeps a single test (it split the bitwise form)."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, pairs):
    p = s / rel; t = p.read_text()
    for old, new in pairs:
        assert t.count(old) == 1, (rel, t.count(old), old[:90]); t = t.replace(old, new)
    p.write_text(t)
edit('include/nh_ctx_gen.h', [
    ('int g_nh_any_worm; /* mb */', 'int g_nh_any_worm; /* mb */ int g_nh_rogue_lev; /* mb4 */'),
    ('#define nh_any_worm (nh_cur->g_nh_any_worm)\n', '#define nh_any_worm (nh_cur->g_nh_any_worm)\n#define nh_rogue_lev (nh_cur->g_nh_rogue_lev)\n')])
edit('src/mon.c', [
    ('        nh_any_worm = acc != 0;\n    }\n', '        nh_any_worm = acc != 0;\n    }\n    nh_rogue_lev = Is_rogue_level(&u.uz); /* mb4 */\n')])
edit('src/monmove.c', [
    ('''        if (cand & door_n) {
            /* mfndpos(): a closed door needs OPENDOOR, a locked one UNLOCKDOOR, unless amorphous (can_fog excluded) or a doorbuster */
            unsigned int dbits = cand & door_n;
            if (!(spw & SPW_AMORPHOUS) && !doorbuster) {
                while (dbits) {''', '''        {
            /* mfndpos(): a closed door needs OPENDOOR, a locked one UNLOCKDOOR, unless amorphous (can_fog excluded) or a doorbuster */
            unsigned int dbits = cand & door_n & (0U - (unsigned int) (!(spw & SPW_AMORPHOUS) & !doorbuster));
            int db = dbits ? __builtin_ctz(dbits) : 4, ddm = NH_TILE(omx - 1 + db / 3, omy - 1 + db % 3).rmflags;
            if (!((dbits & (dbits - 1)) | (dbits & (0U - (unsigned int) ((ddm & D_LOCKED) != 0))))) /* mb4: one door, not locked */
                cand &= ~(dbits & (0U - (unsigned int) (((ddm & D_CLOSED) != 0) & !can_open)));
            else {
                while (dbits) {'''),
    ('''        if ((cand & 0x145U) & ((0U - (unsigned int) origin_door) | door_n)) { /* v2.3d: one test, same as (diag && (origin door || diag door)) */''',
     '''        if (!(((cand & 0x145U & door_n) & ((cand & 0x145U & door_n) - 1)) | nh_rogue_lev)) { /* mb4: at most one diagonal door, not Rogue */
            unsigned int dg = cand & 0x145U, dd = dg & door_n;
            int b = dd ? __builtin_ctz(dd) : 4;
            unsigned int odm = (unsigned int) (NH_TILE(omx, omy).rmflags & ~D_BROKEN) & (0U - (unsigned int) origin_door);
            unsigned int xdm = (unsigned int) (NH_TILE(omx - 1 + b / 3, omy - 1 + b % 3).rmflags & ~D_BROKEN) & (0U - (unsigned int) (dd != 0));
            cand &= ~((dg & (0U - (unsigned int) (odm != 0))) | (dd & (0U - (unsigned int) (xdm != 0))));
        } else if ((cand & 0x145U) & ((0U - (unsigned int) origin_door) | door_n)) { /* v2.3d: one test, same as (diag && (origin door || diag door)) */'''),
    ('''        if ((spw & SPW_LEPRECHAUN) && (appr == 1)) {''', '''        if (__extension__ ({ unsigned int lt = ((spw & SPW_LEPRECHAUN) != 0) & (appr == 1); __asm__("" : "+r"(lt)); lt; })) { /* mb4: one register, one test */''')])
print('mb4 applied')
