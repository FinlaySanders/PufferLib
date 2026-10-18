# 2026-10-18: everything since the 10-16 08:09 backup onto the pufferlib backup branch (engine pk_lg goes onto fast-nle as a commit, separately)
from pathlib import Path
import hashlib, shutil, subprocess, os
ROOT = Path('/puffertank/optimization-backup-20261008'); PUFFER = ROOT / 'pufferlib'; FN = ROOT / 'fast-nle'; EXP = Path('/puffertank/experiments')
OUT = PUFFER / 'optimization-backup/20261018'
REF = Path('/tmp/claude-0/-puffertank-pufferlib/6445c370-8cc3-4880-b660-5f83a21b200b/scratchpad/ref_ts').stat().st_mtime
OK = {'.md', '.py', '.sh', '.patch', '.json', '.c', '.h', '.cu', '.cuh', '.cc', '.txt', '.log', '.env', '.ini'}
SKIP_DIRS = {'runs', 'engines', 'clang_sanity', 'source', 'source_cs', 'pr693', 'pr693-base', 'binaries', '__pycache__'}
n = 0
def sha(p): return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def copy(src, rel):
    global n
    dst = OUT / rel; dst.parent.mkdir(parents=True, exist_ok=True); shutil.copy2(src, dst)
    assert sha(dst) == sha(src), src; n += 1
def small_text(p): return p.is_file() and not p.is_symlink() and p.suffix in OK and p.stat().st_size <= 2 * 1024 * 1024

CAMPAIGNS = ['nethack-24h-20261009', 'nethack-compact-state-20261008', 'nethack-engine-lines-20261014', 'nethack-headroom-20261015',
             'nethack-phase-batch-20261017', 'nethack-s1-kernel-20261016', 'nethack-s2-packer-20261016', 'nethack-s2-sweep-20261016',
             'nethack-scheduler-20261012', 'v50-mature-20261018']
for c in CAMPAIGNS:
    base = EXP / c
    for dirpath, dirnames, filenames in os.walk(base):
        rel_dir = Path(dirpath).relative_to(base)
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS and not d.startswith('build')]
        for f in filenames:
            p = Path(dirpath) / f
            if f.startswith('run_') and f.endswith('.sh'): continue
            if small_text(p) and p.stat().st_mtime > REF: copy(p, Path(c) / rel_dir / f)
s2a = EXP / 'nethack-s2-sweep-20261016/s2a/source'
for p in s2a.rglob('*'):
    if small_text(p) and p.stat().st_mtime > REF: copy(p, Path('nethack-s2-sweep-20261016/s2a/source') / p.relative_to(s2a))
docs = n; print('campaign documents', docs)

DIRS = ['src', 'include', 'win/rl', 'win/tty', 'sys/unix', 'sys/share', 'util', 'dat', 'nle', 'CMakeLists.txt']
def files(root):
    out = {}
    for d in DIRS:
        p = root / d
        if p.is_file(): out[d] = p; continue
        if not p.is_dir(): continue
        for f in p.rglob('*'):
            if f.is_file() and not f.name.endswith(('.orig', '.rej', '.pyc')) and '__pycache__' not in f.parts: out[str(f.relative_to(root))] = f
    return out
tip = files(FN); tiph = {k: sha(v) for k, v in tip.items()}
npatch = 0
for camp in ['nethack-engine-lines-20261014', 'nethack-s1-kernel-20261016']:
    for E in sorted((EXP / camp / 'engines').glob('*/source')):
        if E.is_symlink() or E.parent.is_symlink(): continue
        m = files(E); diff = sorted(k for k in set(m) | set(tip) if (sha(m[k]) if k in m else None) != tiph.get(k))
        if not diff: continue
        chunks = []
        for k in diff:
            a = str(tip[k]) if k in tip else '/dev/null'; b = str(m[k]) if k in m else '/dev/null'
            r = subprocess.run(['diff', '-u', '--label', f'a/{k}', '--label', f'b/{k}', a, b], capture_output=True, text=True, errors='replace')
            chunks.append(r.stdout)
        dst = OUT / 'engine-patches' / camp / f'{E.parent.name}.patch'; dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_text(f'# engines/{E.parent.name} vs fast-nle backup 1c0656e47 ({len(diff)} files)\n' + ''.join(chunks)); npatch += 1
print('engine patches', npatch)

PK = EXP / 'nethack-engine-lines-20261014/engines/pk_lg'
for p in sorted((PK / 'profiles').iterdir()): copy(p, Path('engine-pk_lg/profiles') / p.name)
for f in ['manifest.json', 'commands.json']:
    if (PK / f).stat().st_size <= 2 * 1024 * 1024: copy(PK / f, Path('engine-pk_lg') / f)
copy(EXP / 'nethack-engine-lines-20261014/build_pgo.py', 'engine-pk_lg/build_pgo.py')

TS = EXP / 'nethack-scheduler-20261012/trainer/source_cs'
for dirpath, dirnames, filenames in os.walk(TS):
    dirnames[:] = [d for d in dirnames if d not in {'vendor', 'resources', 'checkpoints', 'logs', '.git', '__pycache__'} and not d.startswith(('build', 'raylib'))]
    for f in filenames:
        p = Path(dirpath) / f
        if small_text(p) or (p.is_file() and f in ('build.sh', 'setup.py', 'pyproject.toml')): copy(p, Path('trainer-source_cs') / p.relative_to(TS))

W = sorted((EXP / 'nethack-24h-20261009/runs/fz_mature/checkpoints').glob('*/*/*.bin'))[-1]
copy(W, Path('weights/fz_mature') / W.name)

for p in sorted(Path('/root/.claude/projects/-puffertank-pufferlib/memory').glob('*.md')): copy(p, Path('claude-memory') / p.name)

(OUT / 'repo-live').mkdir(parents=True, exist_ok=True)
fp = subprocess.run(['git', '-C', '/puffertank/pufferlib-cublas-workspace', 'format-patch', '-1', '--stdout', 'a8ad6448'], capture_output=True, text=True, check=True).stdout
(OUT / 'repo-live/pufferlib-cublas-workspace_a8ad6448.patch').write_text(fp)
d = subprocess.run(['git', '-C', '/puffertank/pr693-ws32', 'diff', 'HEAD'], capture_output=True, text=True, check=True).stdout
(OUT / 'repo-live/pr693-ws32_uncommitted.diff').write_text(d)
print('copied total', n)
