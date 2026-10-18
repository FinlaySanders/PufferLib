"""hunt: RND logs every draw (modulus, result, caller of the draw function as lib offset) to NLE_RNG_TRACE (a file path)."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/rnd.c'; t = p.read_text()
old = '''static int
RND(int x)
{'''
assert t.count(old) == 1
t = t.replace(old, '''#include <dlfcn.h>
static __thread FILE *nh_hunt_fp; static __thread long nh_hunt_n; static __thread int nh_hunt_init;
static void __attribute__((noinline)) nh_hunt(int x, int r, void *ra1)
{
    Dl_info di;
    if (!nh_hunt_init) { const char *e = getenv("NLE_RNG_TRACE"); nh_hunt_init = 1; if (e) nh_hunt_fp = fopen(e, "w"); }
    if (!nh_hunt_fp) return;
    if (dladdr(ra1, &di) && di.dli_fbase) fprintf(nh_hunt_fp, "%ld %d %d %lx\\n", nh_hunt_n++, x, r, (unsigned long) ((char *) ra1 - (char *) di.dli_fbase));
    else fprintf(nh_hunt_fp, "%ld %d %d ?\\n", nh_hunt_n++, x, r);
}
static int __attribute__((noinline))
RND(int x)
{''')
old2 = '''    return nle_rng_trace("RND", x, r);
}'''
assert t.count(old2) == 1
t = t.replace(old2, '''    nh_hunt(x, r, __builtin_return_address(1));
    return r;
}''')
p.write_text(t)
print('rngtrace applied')
