#!/usr/bin/env python3
"""Compare ancestry queries with and without the commit-graph ancestry store.

Clones a few open-source repositories (treeless by default), pins them to the
commits in cases.json, and times each case with every given Git binary: with
the classic walk, and, for binaries that support the ancestry store, with the
store as well. Outputs are checked against the expected ones.

    ancestry-bench.py --build
    ancestry-bench.py --list
    ancestry-bench.py --repos git,kubernetes --runs 5 --interleave GIT...

With --build, it first builds HEAD of the Git repository it lives in.

Only the Python standard library is needed. See README.md.
"""
import argparse, fnmatch, hashlib, json, os, platform, re, shutil, statistics
import subprocess, sys, tarfile, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
ENV = dict(os.environ)
TMP = None
CLONE_GIT = 'git'


def log(msg=''):
    print(msg, flush=True)


def fmt_t(s):
    if s is None:
        return '-'
    return f'{s * 1000:.1f} ms' if s < 10 else f'{s:.1f} s'


def fmt_size(n):
    for unit in ('B', 'KiB', 'MiB', 'GiB'):
        if n < 1024 or unit == 'GiB':
            return f'{n:.0f} {unit}' if unit == 'B' else f'{n:.1f} {unit}'
        n /= 1024


def du(path):
    total = 0
    for root, _, files in os.walk(path):
        for f in files:
            try:
                total += os.lstat(os.path.join(root, f)).st_size
            except OSError:
                pass
    return total


def clean_env(home):
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(HOME=home, XDG_CONFIG_HOME=home, GIT_CONFIG_NOSYSTEM='1',
               GIT_CONFIG_GLOBAL=os.devnull, LC_ALL='C', LANG='C')
    return env


def timed(cmd, env, timeout, stdin=None):
    """Run cmd; return (exit code or None on timeout, stdout, seconds, peak RSS
    in bytes)."""
    t0 = time.perf_counter()
    p = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         stdin=subprocess.PIPE if stdin else subprocess.DEVNULL)
    killed = []
    timer = threading.Timer(timeout, lambda: (killed.append(1), p.kill()))
    timer.start()
    try:
        if stdin:
            p.stdin.write(stdin)
            p.stdin.close()
        out = p.stdout.read()
        _, status, ru = os.wait4(p.pid, 0)
    finally:
        timer.cancel()
    p.returncode = 0  # reaped by wait4
    dt = time.perf_counter() - t0
    rss = ru.ru_maxrss * (1 if sys.platform == 'darwin' else 1024)
    if killed:
        return None, out, dt, rss
    return os.waitstatus_to_exitcode(status), out, dt, rss


class Binary:
    def __init__(self, label, path, name=None):
        self.label, self.path, self.name = label, path, name
        self.version = self.git(None, ['version'])[1].decode().strip()
        # commit-graph needs a repository even for -h.
        probe = os.path.join(TMP, f'probe-{label}.git')
        self.git(None, ['init', '--quiet', '--bare', probe])
        _, out, err = self.git(probe, ['commit-graph', 'write', '-h'])
        self.ancestry = re.search(rb'--(\[no-\])?ancestry\b', out + err) is not None
        self.id = hashlib.sha256((path + self.version).encode()).hexdigest()[:8]

    def git(self, repo, args, cfg=(), env=None, inp=None):
        cmd = [self.path] + ([f'--git-dir={repo}'] if repo else []) + list(cfg) + list(args)
        p = subprocess.run(cmd, env=env or ENV, capture_output=True, input=inp)
        return p.returncode, p.stdout, p.stderr

    def variants(self):
        if not self.ancestry:
            return [('walk', [])]
        return [('walk', ['-c', 'commitGraph.readAncestry=false']),
                ('store', ['-c', 'commitGraph.readAncestry=true'])]


# --- building ----------------------------------------------------------------

def build_binaries(revs, workdir, make_args):
    """Build `revs` of the Git repository this script lives in, alike, and
    return [(label, path)]. Builds are kept in workdir/builds."""
    top = subprocess.run(['git', '-C', HERE, 'rev-parse', '--show-toplevel'],
                         capture_output=True, text=True)
    if top.returncode:
        sys.exit('--build needs the script to live in a Git repository')
    top = top.stdout.strip()
    revs = revs or ['HEAD']
    out = []
    for rev in revs:
        sha = subprocess.run(['git', '-C', top, 'rev-parse', '--verify', f'{rev}^{{commit}}'],
                             capture_output=True, text=True)
        if sha.returncode:
            sys.exit(f'--build: unknown revision {rev}')
        sha = sha.stdout.strip()
        label = f'{rev} ({sha[:10]})' if rev != sha else sha[:10]
        d = os.path.abspath(os.path.join(workdir, 'builds', sha[:12]))
        binary = os.path.join(d, 'src', 'git')
        if os.path.exists(binary):
            log(f'{label}: built before, in {d}')
            out.append((label, binary))
            continue
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(os.path.join(d, 'src'))
        log(f'{label}: building in {d}')
        t = time.perf_counter()
        archive = subprocess.Popen(['git', '-C', top, 'archive', '--format=tar', sha],
                                   stdout=subprocess.PIPE)
        with tarfile.open(fileobj=archive.stdout, mode='r|') as tar:
            try:
                tar.extractall(os.path.join(d, 'src'), filter='tar')
            except TypeError:  # Python before 3.12 without the backport
                tar.extractall(os.path.join(d, 'src'))
        archive.wait()
        with open(os.path.join(d, 'build.log'), 'w') as buildlog:
            rc = subprocess.run(['make', '-C', os.path.join(d, 'src'), f'-j{os.cpu_count()}',
                                 *make_args], stdout=buildlog, stderr=subprocess.STDOUT).returncode
        if rc or not os.path.exists(binary):
            with open(os.path.join(d, 'build.log')) as f:
                tail = f.readlines()[-15:]
            sys.exit(f'{label}: build failed; the end of {d}/build.log:\n' + ''.join(tail))
        log(f'{label}: built in {time.perf_counter() - t:.0f} s')
        out.append((label, binary))
    return out


# --- repositories ------------------------------------------------------------

def pinned_refs(spec):
    return [(f"refs/heads/{spec['branch']}", spec['pinned'])] + [tuple(t) for t in spec['tips']]


def missing_commits(git, repo, shas):
    _, out, _ = git.git(repo, ['cat-file', '--batch-check'],
                        inp=''.join(s + '\n' for s in shas).encode())
    return [line.split()[0].decode() for line in out.splitlines() if line.endswith(b' missing')]


def prepare_base(spec, workdir, git, full):
    """Clone the repository once for all binaries, and fetch what it lacks."""
    base = os.path.join(workdir, 'repos', f"{spec['name']}.git")
    if not os.path.exists(os.path.join(base, 'HEAD')):
        os.makedirs(os.path.dirname(base), exist_ok=True)
        tmp = base + '.tmp'
        shutil.rmtree(tmp, ignore_errors=True)
        args = ['clone', '--bare', '--quiet'] + ([] if full else ['--filter=tree:0'])
        log(f"{spec['name']}: cloning {spec['url']} ({'full' if full else 'treeless'}), "
            f"about {spec.get('clone_size', 'unknown size')}")
        t = time.perf_counter()
        p = subprocess.run([CLONE_GIT] + args + [spec['url'], tmp], env=ENV,
                           capture_output=True)
        rc, err = p.returncode, p.stderr
        if rc:
            sys.exit(f"{spec['name']}: clone failed: {err.decode().strip()}")
        os.rename(tmp, base)
        log(f"{spec['name']}: cloned in {time.perf_counter() - t:.0f} s, {fmt_size(du(base))}")
    shas = sorted({s for _, s in pinned_refs(spec)} |
                  {s for c in spec['cases'] for s in c.get('needs', [])})
    missing = missing_commits(git, base, shas)
    if missing:
        log(f"{spec['name']}: fetching {len(missing)} commits that the clone lacks")
        subprocess.run([CLONE_GIT, f'--git-dir={base}', 'fetch', '--quiet', '--no-tags',
                        '--no-write-fetch-head'] + ([] if full else ['--filter=tree:0'])
                       + ['origin'] + missing, env=ENV, capture_output=True)
        missing = missing_commits(git, base, shas)
    if missing:
        log(f"{spec['name']}: {len(missing)} commits unavailable; "
            "their refs and the cases that need them are skipped")
    return base, set(missing)


def prepare_view(spec, base, missing, binary, workdir):
    """A repository for one binary: the base's objects, only the pinned refs,
    and its own commit graph and store."""
    view = os.path.join(workdir, 'views', f"{spec['name']}-{binary.id}.git")
    if not os.path.exists(os.path.join(view, 'HEAD')):
        os.makedirs(os.path.dirname(view), exist_ok=True)
        binary.git(None, ['init', '--quiet', '--bare', view])
        with open(os.path.join(view, 'objects', 'info', 'alternates'), 'w') as f:
            f.write(os.path.join(os.path.abspath(base), 'objects') + '\n')
        cmds = ''.join(f'update {r} {s}\n' for r, s in pinned_refs(spec) if s not in missing)
        binary.git(view, ['update-ref', '--stdin'], inp=cmds.encode())
        binary.git(view, ['symbolic-ref', 'HEAD', f"refs/heads/{spec['branch']}"])
    return view


def graph_files(view):
    info = os.path.join(view, 'objects', 'info')
    files = [os.path.join(info, 'commit-graph')]
    d = os.path.join(info, 'commit-graphs')
    if os.path.isdir(d):
        files += [os.path.join(d, f) for f in os.listdir(d)]
    return [f for f in files if os.path.isfile(f)]


def remove_graphs(view):
    for f in graph_files(view):
        os.chmod(f, 0o644)
        os.unlink(f)


def trace_stats(path):
    out = {}
    try:
        with open(path) as f:
            for line in f:
                if '"key":"statistics"' in line and '"category":"ancestry"' in line:
                    out = json.loads(line)['value']
        os.unlink(path)
    except (OSError, ValueError):
        pass
    return out


def store_serves(binary, view, branch):
    trace = os.path.join(TMP, 'probe.json')
    binary.git(view, ['rev-list', '--count', f'refs/heads/{branch}'],
               cfg=['-c', 'commitGraph.readAncestry=true'],
               env=dict(ENV, GIT_TRACE2_EVENT=trace))
    return trace_stats(trace).get('served', 0) > 0


def build(spec, view, binary, rebuild, results):
    """Write the commit graph, and the store if the binary supports it, timing
    both when they are (re)built."""
    if graph_files(view) and not rebuild and \
       (not binary.ancestry or store_serves(binary, view, spec['branch'])):
        log(f"  {binary.label}: commit graph{' and store' if binary.ancestry else ''}"
            " already written (--rebuild times them)")
        return
    timings = {}
    steps = [('graph', ['--no-ancestry'] if binary.ancestry else [])]
    if binary.ancestry:
        steps.append(('graph+store', ['--ancestry']))
    for kind, extra in steps:
        remove_graphs(view)
        rc, _, dt, rss = timed([binary.path, f'--git-dir={view}', 'commit-graph', 'write',
                                '--reachable', '--no-progress', *extra], ENV, 3600)
        if rc:
            sys.exit(f"{spec['name']}: commit-graph write failed with {binary.label}")
        timings[kind] = dict(seconds=dt, rss=rss)
    sizes = {'graph': 0, 'store': 0}
    for f in graph_files(view):
        sizes['store' if f.endswith('.ancestry') else 'graph'] += os.path.getsize(f)
    g = timings['graph']
    log(f"  {binary.label}: commit graph {fmt_ms(g['seconds'])}"
        + (f", with the store {fmt_ms(timings['graph+store']['seconds'])}"
           if 'graph+store' in timings else ''))
    results['builds'].append(dict(repo=spec['name'], binary=binary.label, timings=timings,
                                  sizes=sizes))


# --- cases -------------------------------------------------------------------

SKEW = 'skew'


def check(case, rc, out, mode):
    """True for the expected output; SKEW for the walk's known overcount."""
    if rc != case.get('exit', 0):
        return False
    if 'expect_one_of' in case:
        return out.decode().strip() in case['expect_one_of']
    digest = hashlib.sha256(out).hexdigest()
    if digest == case['expect']:
        return True
    return SKEW if mode == 'walk' and digest == case.get('walk_expect') else False


def measure(case, variant, timeout):
    binary, mode, cfg, view, _ = variant
    rc, out, dt, rss = timed([binary.path, f'--git-dir={view}', *cfg, *case['args']],
                             ENV, timeout)
    return dict(seconds=None if rc is None else dt, rss=rss,
                ok=None if rc is None else check(case, rc, out, mode))


def served(case, variant):
    binary, mode, cfg, view, _ = variant
    if mode != 'store':
        return None
    trace = os.path.join(TMP, 'case.json')
    binary.git(view, case['args'], cfg=cfg, env=dict(ENV, GIT_TRACE2_EVENT=trace))
    s = trace_stats(trace)
    return f"served {s.get('served', 0)}, declined {s.get('declined', 0)}"


# --- reporting ---------------------------------------------------------------

# Operations in report order, and the parameters of their cases in order.
OPERATIONS = [
    ('count', 'rev-list --count <branch>', 'rev-list --count M'),
    ('range', 'rev-list --count <target>..<head>', 'rev-list --count T..H'),
    ('ahead-behind', 'rev-list --left-right --count <target>...<head>',
     'rev-list --left-right --count T...H'),
    ('merge-base', 'merge-base <target> <head>', 'merge-base T H'),
    ('merge-base-all', 'merge-base --all <target> <head>', 'merge-base --all T H'),
    ('is-ancestor', 'merge-base --is-ancestor', 'merge-base --is-ancestor'),
    ('tips-ahead-behind', "for-each-ref --format='%(ahead-behind:<branch>)' <tips>",
     'for-each-ref %(ahead-behind:M)'),
    ('tips-merged', 'for-each-ref --merged=<branch> <tips>', 'for-each-ref --merged=M'),
]
CLASSES = {'near': 'near', 'far': 'far', 'very-far': 'very far', 'criss-cross': 'criss-cross'}


def classify_case(case, spec):
    """The operation and parameters of a case."""
    if 'operation' in case:
        return case['operation'], case['case']
    cid = case['id']
    if cid == 'count-branch':
        return 'count', 'whole branch'
    if cid == 'ahead-behind-tips':
        return 'tips-ahead-behind', 'tips'
    if cid == 'merged-tips':
        return 'tips-merged', 'tips'
    if cid == 'is-ancestor-merged':
        return 'is-ancestor', 'merged, yes'
    for prefix, op in (('merge-base-all-', 'merge-base-all'), ('merge-base-', 'merge-base'),
                       ('ahead-behind-', 'ahead-behind'), ('range-count-', 'range'),
                       ('is-ancestor-', 'is-ancestor')):
        if cid.startswith(prefix):
            rest = cid[len(prefix):]
            if op == 'is-ancestor' and rest.endswith('-no'):
                return op, CLASSES.get(rest[:-3], rest[:-3]) + ', no'
            return op, CLASSES.get(rest, rest)
    return cid, ''


KINDS = ['whole branch', 'pull request', 'release', 'old commit', 'merged', 'tips']
DISTANCES = ['near', 'far', 'very far', 'criss-cross']


def case_order(label):
    """Sort cases by kind, then distance, then the rest of the label."""
    parts = label.split(', ')
    kind = KINDS.index(parts[0]) if parts[0] in KINDS else len(KINDS)
    dist = DISTANCES.index(parts[1]) if len(parts) > 1 and parts[1] in DISTANCES else 0
    return kind, dist, label


def fmt_ms(s):
    if s is None:
        return '-'
    if s < 0.1:
        return f'{s * 1000:.1f} ms'
    if s < 1:
        return f'{s * 1000:.0f} ms'
    return f'{s:.2f} s' if s < 10 else f'{s:.1f} s'


def fmt_x(walk, other):
    if not walk or not other:
        return ''
    x = walk / other
    return f'{x:.1f}×' if x < 10 else f'{x:.0f}×'


def table(title, headers, groups, right):
    """Render a box-drawn table: groups of rows separated by rules."""
    widths = [len(h) for h in headers]
    for g in groups:
        for r in g:
            widths = [max(w, len(c)) for w, c in zip(widths, r)]

    def line(l, m, r):
        return l + m.join('─' * (w + 2) for w in widths) + r

    def cells(row):
        return '│' + '│'.join(f' {c.rjust(w) if right[i] else c.ljust(w)} '
                              for i, (c, w) in enumerate(zip(row, widths))) + '│'
    out = [title, line('┌', '┬', '┐'), cells(headers), line('├', '┼', '┤')]
    for i, g in enumerate(groups):
        if i:
            out.append(line('├', '┼', '┤'))
        out += [cells(r) for r in g]
    out.append(line('└', '┴', '┘'))
    return '\n'.join(out)


def median(runs):
    times = [r['seconds'] for r in runs if r['seconds'] is not None]
    return statistics.median(times) if times else None


def cell(runs):
    oks = {r['ok'] for r in runs}
    if None in oks:
        return 'timeout'
    t = fmt_ms(median(runs))
    if oks == {True}:
        return t
    return t + ' *' if oks == {SKEW} else t + ' WRONG'


def speedups(variants):
    """For each store variant, the walk of the same binary; with no store, the
    last variant against the first."""
    pairs = []
    for v in variants:
        if v[1] == 'store':
            walk = next(w for w in variants if w[0] is v[0] and w[1] == 'walk')
            pairs.append((walk[4], v[4], 'store' if v[4] == 'store' else f"{v[0].label} store"))
    if not pairs and len(variants) > 1:
        pairs.append((variants[0][4], variants[-1][4], f"{variants[-1][4]}"))
    return pairs


def progress(spec, case, variants, runs):
    op, param = classify_case(case, spec)
    short = next((o[2] for o in OPERATIONS if o[0] == op), op)
    parts = ' · '.join(f"{v[4]} {cell(runs[(case['id'], v[4])])}" for v in variants)
    log(f"  {short}, {param}: {parts}")


def report(results, variants, runs_desc):
    """One table per operation over all repositories, then the summary."""
    labels = [v[4] for v in variants]
    pairs = speedups(variants)
    rows_by_op, ntips = {}, {}
    for r in results['cases']:
        rows_by_op.setdefault(r['operation'], {}).setdefault(
            (r['repo'], r['parameters']), {})[r['variant']] = r['runs']
        ntips[r['repo']] = r.get('tips', 0)
    repos = list(dict.fromkeys(r['repo'] for r in results['cases']))
    log()
    for op, title, _ in OPERATIONS:
        if op not in rows_by_op:
            continue
        groups = []
        for repo in repos:
            g = []
            entries = sorted(((k, v) for k, v in rows_by_op[op].items() if k[0] == repo),
                             key=lambda e: case_order(e[0][1]))
            for (rp, param), by_variant in entries:
                shown = f'{ntips[repo]} tips' if param == 'tips' else param
                row = [repo if not g else '', shown]
                row += [cell(by_variant[l]) if l in by_variant else '' for l in labels]
                row += [fmt_x(median(by_variant.get(w, [])), median(by_variant.get(s, [])))
                        for w, s, _ in pairs]
                g.append(row)
            if g:
                groups.append(g)
        headers = ['repository', 'case'] + labels + [
            'speedup' if len(pairs) == 1 else f'{n} speedup' for _, _, n in pairs]
        right = [False, False] + [True] * (len(labels) + len(pairs))
        rendered = table(f'{title}  ({runs_desc})', headers, groups, right)
        log(rendered)
        if ' * ' in rendered:
            log('* The walk, in committer-date order, counted too many commits because of\n'
                '  clock skew; the store\'s count is exact.')
        log()
    if not pairs:
        return
    w, st, name = pairs[0]
    groups = []
    for op, _, short in OPERATIONS:
        params = sorted({k[1] for k in rows_by_op.get(op, {})}, key=case_order)
        g = []
        for param in params:
            row = [short if not g else '', param]
            for repo in repos:
                by_variant = rows_by_op[op].get((repo, param))
                row.append(fmt_x(median(by_variant.get(w, [])), median(by_variant.get(st, [])))
                           if by_variant else '')
            g.append(row)
        if g:
            groups.append(g)
    log(table(f'Speedup of the {name} over the walk (T: target, H: head, M: default branch)',
              ['operation', 'case'] + repos, groups, [False, False] + [True] * len(repos)))


def build_report(results):
    if not results['builds']:
        return
    rows = []
    for b in results['builds']:
        g, st = b['timings']['graph'], b['timings'].get('graph+store')
        rows.append([b['repo'], b['binary'], fmt_ms(g['seconds']), fmt_size(b['sizes']['graph']),
                     fmt_size(g['rss']),
                     fmt_ms(max(st['seconds'] - g['seconds'], 0)) if st else '',
                     fmt_size(b['sizes']['store']) if st else '',
                     fmt_size(st['rss']) if st else ''])
    groups = []
    for r in rows:
        if groups and groups[-1][0][0] == r[0]:
            r[0] = ''
            groups[-1].append(r)
        else:
            groups.append([r])
    log(table('commit-graph write --reachable, without and with the store',
              ['repository', 'binary', 'graph', 'size', 'peak RSS', 'store adds', 'size',
               'peak RSS'], groups, [False, False] + [True] * 6))
    log()


def run_cases(spec, cases, variants, args, results):
    log(f"  {len(cases)} cases")
    runs = {(c['id'], v[4]): [] for c in cases for v in variants}

    def once(c, v):
        return measure(c, v, args.timeout)
    if args.interleave:
        for c in cases:
            for v in variants:
                for _ in range(args.warmup):
                    once(c, v)
        for _ in range(args.runs):
            for c in cases:
                for v in variants:
                    runs[(c['id'], v[4])].append(once(c, v))
    for c in cases:
        if not args.interleave:
            for v in variants:
                for _ in range(args.warmup):
                    once(c, v)
                runs[(c['id'], v[4])] = [once(c, v) for _ in range(args.runs)]
        progress(spec, c, variants, runs)
        op, param = classify_case(c, spec)
        for v in variants:
            results['cases'].append(dict(repo=spec['name'], case=c['id'], operation=op,
                                         parameters=param, tips=len(spec['tips']), variant=v[4],
                                         served=served(c, v), runs=runs[(c['id'], v[4])]))


def list_cases(repos, names, pats):
    for n in names:
        spec = repos[n]
        log(f"{n}: {spec['url']}, {spec['branch']} at {spec['pinned'][:12]}, "
            f"{len(spec['tips'])} tips, clone about {spec.get('clone_size', '?')}")
        for c in spec['cases']:
            if any(fnmatch.fnmatch(c['id'], p) for p in pats):
                log(f"  {c['id']:<30} {fmt_t(c.get('walk_seconds')):>10} walk  {c['about']}")


def main():
    global ENV, TMP, CLONE_GIT
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('git', nargs='*', help='Git binaries to compare; the first is the baseline')
    ap.add_argument('--build', nargs='*', metavar='REV',
                    help='build these revisions of the Git repository the script is in '
                    '(default: HEAD), and compare them before any binaries given')
    ap.add_argument('--make-args', default='git NO_RUST=1',
                    help='make arguments for --build (default: "git NO_RUST=1")')
    ap.add_argument('--clone-git', default='git',
                    help='the Git that clones and fetches (default: git on PATH)')
    ap.add_argument('--repos', help='comma-separated repositories (default: all)')
    ap.add_argument('--cases', help='comma-separated case patterns, such as "merge-base*"')
    ap.add_argument('--runs', type=int, default=3, help='timed runs per case (default: 3)')
    ap.add_argument('--warmup', type=int, default=1, help='untimed runs first (default: 1)')
    ap.add_argument('--interleave', action='store_true',
                    help='alternate the variants in every round, and print when done')
    ap.add_argument('--timeout', type=float, default=60,
                    help='seconds a command may take (default: 60)')
    ap.add_argument('--workdir', default='ancestry-bench-data',
                    help='where clones and copies go (default: ./ancestry-bench-data)')
    ap.add_argument('--full', action='store_true', help='clone with trees and blobs')
    ap.add_argument('--rebuild', action='store_true',
                    help='rewrite and time commit graphs and stores that exist')
    ap.add_argument('--manifest', default=os.path.join(HERE, 'cases.json'))
    ap.add_argument('--json', help='also write all measurements to this file')
    ap.add_argument('--list', action='store_true', help='list repositories and cases')
    args = ap.parse_args()

    with open(args.manifest) as f:
        repos = json.load(f)['repos']
    names = (args.repos.split(',') if args.repos else
             [n for n in repos if repos[n].get('default', True) or args.list])
    for n in names:
        if n not in repos:
            sys.exit(f'unknown repository {n}; known: {", ".join(repos)}')
    pats = args.cases.split(',') if args.cases else ['*']
    if args.list:
        return list_cases(repos, names, pats)
    if not args.git and args.build is None:
        ap.error('give at least one Git binary, or --build')

    CLONE_GIT = shutil.which(args.clone_git) or args.clone_git
    TMP = tempfile.mkdtemp(prefix='ancestry-bench-')
    os.makedirs(os.path.join(TMP, 'home'))
    ENV = clean_env(os.path.join(TMP, 'home'))
    paths = []
    if args.build is not None:
        paths += build_binaries(args.build, args.workdir, args.make_args.split())
    paths += [(None, os.path.abspath(shutil.which(p) or p)) for p in args.git]
    binaries = []
    log()
    for i, (name, path) in enumerate(paths):
        b = Binary(chr(ord('A') + i), path, name)
        binaries.append(b)
        log(f"{b.label}: {name + ', ' if name else ''}{b.version} ({b.path})"
            f"{', with the ancestry store' if b.ancestry else ''}")
    results = dict(host=dict(platform=platform.platform(), machine=platform.machine(),
                             cpus=os.cpu_count(), python=platform.python_version()),
                   binaries=[dict(label=b.label, path=b.path, version=b.version,
                                  ancestry=b.ancestry) for b in binaries],
                   args=vars(args), builds=[], cases=[])
    try:
        for n in names:
            spec = dict(repos[n], name=n)
            log(f"\n== {n}: {spec['url']}, {spec['branch']} at {spec['pinned'][:12]}")
            base, missing = prepare_base(spec, args.workdir, binaries[0], args.full)
            variants = []
            for b in binaries:
                view = prepare_view(spec, base, missing, b, args.workdir)
                build(spec, view, b, args.rebuild, results)
                for mode, cfg in b.variants():
                    variants.append((b, mode, cfg, view,
                                     mode if len(binaries) == 1 else f'{b.label} {mode}'))
            cases = [c for c in spec['cases']
                     if any(fnmatch.fnmatch(c['id'], p) for p in pats)
                     and not set(c.get('needs', [])) & missing]
            run_cases(spec, cases, variants, args, results)
        build_report(results)
        report(results, variants, f"median of {args.runs} run{'s' if args.runs != 1 else ''}"
               + (', interleaved' if args.interleave else ''))
    finally:
        shutil.rmtree(TMP, ignore_errors=True)
        if args.json:
            with open(args.json, 'w') as f:
                json.dump(results, f, indent=1)
            log(f'\nwrote {args.json}')


if __name__ == '__main__':
    main()
