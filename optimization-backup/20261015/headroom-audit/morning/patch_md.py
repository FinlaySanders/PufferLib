"""md: mcalcdistress() tests the three per-turn monster timers (mblinded, mfrozen, mfleetim) with one masked 8-byte load; the
mask is probed from the struct layout once (like the eligibility masks) and the original three statements run only when a timer
is set. Exact: with all three zero those statements do nothing. Falls back to the original when the fields span > 8 bytes."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/mon.c'; t = p.read_text()
old = '''#ifdef NH_MT2_CG
NH_CYC_WRAPV(mcalcdistress, (void), (void), mcalcdistress_impl(), nh_cyc_mcalcdistress)
#endif'''
assert t.count(old) == 1
t = t.replace(old, '''/* md: the three timer bitfields as one probed mask */
static unsigned nh_md_off;
static unsigned long long nh_md_mask;
static int nh_md_ok, nh_md_ready;
static pthread_once_t nh_md_once = PTHREAD_ONCE_INIT;
static void
nh_md_init(void)
{
    struct monst pm;
    unsigned char mb[sizeof(struct monst)];
    size_t i;
    int lo = -1, hi = -1, k;
    memset(mb, 0, sizeof mb);
    for (k = 0; k < 3; k++) {
        memset(&pm, 0, sizeof pm);
        if (k == 0) pm.mblinded = 127;
        else if (k == 1) pm.mfrozen = 127;
        else pm.mfleetim = 127;
        for (i = 0; i < sizeof pm; i++) mb[i] |= ((const unsigned char *) &pm)[i];
    }
    for (i = 0; i < sizeof mb; i++)
        if (mb[i]) { if (lo < 0) lo = (int) i; hi = (int) i; }
    if (lo >= 0 && hi - lo < 8 && sizeof(struct monst) >= 8) {
        unsigned off = (unsigned) lo + 8 <= sizeof(struct monst) ? (unsigned) lo : (unsigned) (sizeof(struct monst) - 8);
        unsigned long long m = 0;
        for (k = 7; k >= 0; k--) m = (m << 8) | mb[off + k];
        nh_md_off = off; nh_md_mask = m; nh_md_ok = 1;
    }
    __atomic_store_n(&nh_md_ready, 1, __ATOMIC_RELEASE);
}

#ifdef NH_MT2_CG
NH_CYC_WRAPV(mcalcdistress, (void), (void), mcalcdistress_impl(), nh_cyc_mcalcdistress)
#endif''')
old = '''        /* gradually time out temporary problems */
        if (mtmp->mblinded && !--mtmp->mblinded)
            mtmp->mcansee = 1;
        if (mtmp->mfrozen && !--mtmp->mfrozen)
            mtmp->mcanmove = 1;
        if (mtmp->mfleetim && !--mtmp->mfleetim)
            mtmp->mflee = 0;'''
assert t.count(old) == 1
t = t.replace(old, '''        /* gradually time out temporary problems */
        {
            unsigned long long w;
            if (!__atomic_load_n(&nh_md_ready, __ATOMIC_ACQUIRE))
                pthread_once(&nh_md_once, nh_md_init);
            memcpy(&w, (const char *) mtmp + nh_md_off, 8);
            if (!nh_md_ok || (w & nh_md_mask)) { /* md: a timer is running */
                if (mtmp->mblinded && !--mtmp->mblinded)
                    mtmp->mcansee = 1;
                if (mtmp->mfrozen && !--mtmp->mfrozen)
                    mtmp->mcanmove = 1;
                if (mtmp->mfleetim && !--mtmp->mfleetim)
                    mtmp->mflee = 0;
            }
        }''')
p.write_text(t)
print('md applied')
