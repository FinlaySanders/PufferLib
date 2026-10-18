# GPU kernel time per epoch from an nsys sqlite: total, busy (union), split by stream (top streams), memcpy time.
import sqlite3, sys, collections
db = sqlite3.connect(sys.argv[1]); epoch_s = float(sys.argv[2]); label = sys.argv[3]
names = dict(db.execute('select id, value from StringIds'))
k = db.execute('select start, end, streamId, shortName from CUPTI_ACTIVITY_KIND_KERNEL').fetchall()
t0 = min(r[0] for r in k); t1 = max(r[1] for r in k); win = (t1 - t0) / 1e9
iv = sorted((r[0], r[1]) for r in k); busy = 0; cs, ce = iv[0]
for s, e in iv[1:]:
    if s > ce: busy += ce - cs; cs, ce = s, e
    else: ce = max(ce, e)
busy += ce - cs
per = collections.Counter(); cnt = collections.Counter()
for s, e, st, n in k: per[st] += e - s; cnt[st] += 1
tot = sum(per.values())
try: mc = sum(e - s for s, e in db.execute('select start, end from CUPTI_ACTIVITY_KIND_MEMCPY'))
except Exception: mc = 0
ep = win / epoch_s
print(f'[{label}] window {win:.2f} s = {ep:.1f} epochs | kernels {len(k)} ({len(k)/ep:.0f}/epoch) | kernel time {tot/1e9/ep*1e3:.0f} ms/epoch | GPU busy (union) {busy/1e9/ep*1e3:.0f} ms/epoch ({100*busy/1e9/win:.0f}%) | memcpy {mc/1e9/ep*1e3:.0f} ms/epoch')
for st, v in per.most_common(8):
    print(f'[{label}]   stream {st}: {v/1e9/ep*1e3:.0f} ms/epoch, {cnt[st]/ep:.0f} kernels/epoch, top: ' + ', '.join(names.get(n, '?')[:28] for n, _ in collections.Counter(n for s, e, s2, n in k if s2 == st).most_common(3)))
