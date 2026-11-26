# ancestry-bench

Compare ancestry queries with and without the commit-graph ancestry store,
on a few open-source repositories, with any Git binaries you give it.

```sh
contrib/ancestry-bench/ancestry-bench.py --list
contrib/ancestry-bench/ancestry-bench.py --build
```

`--build` first builds HEAD of this repository (`make git NO_RUST=1` by
default, see `--make-args`), and runs every case with its walk and with its
store. Give other revisions as `--build REV...`, or Git binaries as
arguments, which come after the built ones, to compare several.

The first run clones the repositories into `./ancestry-bench-data`, which
later runs reuse, as they do the builds. It needs Python 3.9 or later on
Linux or macOS, nothing beyond the standard library, a C toolchain for
`--build`, and Git 2.42 or later for every binary compared. Cloning uses
the `git` on `PATH` (see `--clone-git`).

## What it does

1. Clones each repository bare and treeless (`--filter=tree:0`), which gets
   only the commits, as these queries need nothing else. `--full` clones
   everything instead. `--list` shows roughly how much each clone takes.
2. For each binary, sets up its own copy of each repository that shares the
   clone's objects but has only the refs in `cases.json`: the default branch,
   and the tags and long-lived branches that the batch queries use, all as
   they were on 2026-11-20 at 18:00 UTC. Results therefore do not drift as
   the projects move on.
3. Writes and times the commit graph of each copy, and, for binaries that
   support it, the commit graph with the ancestry store; it reports the
   time, peak memory, and size of both. Copies that already have them are
   reused; `--rebuild` writes and times them again.
4. Runs every case once to warm up, then `--runs` times (3 by default), for
   every variant: each binary with the classic walk, and each binary that
   supports the store with the store as well.

While it runs, the script prints one line per case with each variant's
median time. At the end, it prints a table of the commit graph and store
builds, one table per operation with every repository's cases and each
variant's median time, and a summary of the store's speedup over the walk
of the same binary, by operation and repository. A cell says `WRONG` when
the output differed from the expected one in `cases.json`; for
`merge-base` without `--all`, any of the merge bases counts as correct.
Counts are exact; where the walk, which follows committer dates, counts too
many commits because of clock skew, its cell is marked with `*`.

With `--interleave`, the script runs every case and variant once per round,
which spreads drift on a busy machine evenly over the variants.

`--json FILE` writes every run's time, peak memory, and check, what the
store served, the host, and the binaries' versions, for sharing.

The speedups compare the store with the walk of the same binary. When
comparing several binaries, build them alike: a distribution's Git may be
built with other compiler flags and run the same walk noticeably faster than
one built from source with the defaults.

## Cases

The repositories differ in shape: nixpkgs is wide, with many long-lived
branches merged back and forth; the stable kernels (gregkh/linux) and
chromium are deep, the former with stable branches and thousands of tags;
firefox merges integration branches and uplifts to its release branches;
llvm-project squashes its pull requests; kubernetes and freebsd-src merge
them with merge commits; homebrew-cask keeps release branches far apart from
its main branch. Git itself is a quick smoke test that runs only when named
with `--repos git`.

The pairs of commits come in three kinds, each classed by distance from
the merge base: near (both sides fewer than 100 commits), far (the longer
side 1,000 to 10,000 commits), very far (more than 10,000), and
criss-cross (several merge bases):

- pull request merges, whose first parent is the target branch at merge
  time and whose second is the pull request's head, which is what a pull
  request page asks about; the case of each class takes the pair with the
  median walk time, and only one near pair is kept;
- release pairs: the default branch against tags and long-lived branches;
- old commits: a commit of the default branch 1,000 or more first-parent
  steps back against those tips.

For release pairs and old commits, each class takes the pair whose walk
was slowest: the suite is meant to show that the store works, not how
often a repository's queries benefit. Per pair, the cases run
`merge-base`, `merge-base --all` for criss-cross pairs, `rev-list
--left-right --count`, and, for some, `rev-list --count target..head` and
`merge-base --is-ancestor`. Each repository also counts its default branch
with `rev-list --count`, checks that a merged commit is an ancestor, and
runs `for-each-ref` with `%(ahead-behind:<branch>)` and with `--merged`
over up to 1,000 tags and long-lived branches.

Every case takes vanilla Git at most 10 seconds on the machine that picked
them. Select subsets with `--repos` and `--cases`, such as
`--cases 'merge-base*,ahead-behind*'`.
