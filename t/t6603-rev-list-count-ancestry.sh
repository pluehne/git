#!/bin/sh

test_description='rev-list --count via the commit-graph ancestry store'

. ./test-lib.sh
. "$TEST_DIRECTORY"/lib-ancestry.sh

GIT_TEST_COMMIT_GRAPH=0
GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS=0
GIT_TEST_COMMIT_GRAPH_ANCESTRY=0
export GIT_TEST_COMMIT_GRAPH GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS
export GIT_TEST_COMMIT_GRAPH_ANCESTRY

test_expect_success 'setup: graphed history with an ancestry store' '
	# reads default to off; these tests exercise them
	git config --global commitGraph.readAncestry true &&
	git init &&
	test_commit_bulk --id=c 10 &&
	git branch -M main &&
	git branch side HEAD~5 &&
	git checkout side &&
	test_commit s1 &&
	test_commit s2 &&
	git checkout main &&
	git merge --no-ff -m merge side &&
	ancestry_write &&
	git commit-graph verify --ancestry
'

test_expect_success 'plain count of a single tip fires and is exact' '
	rc_check 1 HEAD &&
	rc_check 1 main &&
	rc_check 1 side
'

test_expect_success 'reads do not depend on the generation version' '
	test_config commitGraph.generationVersion 1 &&
	rc_check 1 main
'

test_expect_success 'count of a tag argument (peeled to commit) fires and is exact' '
	git tag -a -m tag v1 main &&
	rc_check 1 v1
'

test_expect_success 'a tip with one exclude fires and is exact' '
	rc_check 1 HEAD~3..HEAD &&
	rc_check 1 main..side &&
	rc_check 1 side..main &&
	rc_check 1 HEAD --not side &&
	rc_check 1 ^side HEAD &&
	rc_check 1 --max-count=2 side..main &&
	rc_check 1 v1..side
'

test_expect_success 'other ranges and excludes do not fire and stay exact' '
	rc_check 0 main side &&
	rc_check 0 --all &&
	rc_check 0 main..main &&
	rc_check 0 --not main side &&
	rc_check 0 ^main ^side HEAD &&
	rc_check 0 main...side &&
	rc_check 0 --left-right --not main...side
'

test_expect_success '--max-count clamps the count; --skip walks' '
	rc_check 1 --max-count=3 HEAD &&
	rc_check 1 --max-count=1000 HEAD &&
	rc_check 0 --left-right --max-count=3 main...side &&
	rc_check 0 --skip=2 HEAD
'

test_expect_success 'commit filters do not fire and stay exact' '
	rc_check 0 --first-parent HEAD &&
	rc_check 0 --min-parents=2 HEAD &&
	rc_check 0 --max-parents=1 HEAD &&
	rc_check 0 --merges HEAD &&
	rc_check 0 --no-merges HEAD &&
	rc_check 0 --since=2005-01-01 HEAD &&
	rc_check 0 --grep=merge HEAD &&
	rc_check 0 --author=nobody HEAD
'

test_expect_success 'pathspec does not fire and stays exact' '
	rc_check 0 HEAD -- . &&
	rc_check 0 HEAD -- no-such-path
'

test_expect_success 'object counting and marks do not fire and stay exact' '
	rc_check 0 --objects HEAD &&
	rc_check 0 --cherry-mark HEAD...side
'

test_expect_success 'modes that change what is counted or printed decline' '
	rc_check 0 --maximal-only HEAD &&
	rc_check 0 --quiet HEAD &&
	rc_check 0 --bisect-vars HEAD &&
	rc_check 0 --bisect-all HEAD
'

test_expect_success 'other options that change the walk decline' '
	rc_check 0 --left-right --cherry-pick main...side &&
	rc_check 0 --until=2038-01-01 HEAD &&
	rc_check 0 --since-as-filter=2005-01-01 HEAD &&
	rc_check 0 --exclude-first-parent-only HEAD ^side &&
	rc_check 0 --all-match --grep=c --grep=1 HEAD &&
	rc_check 0 -g HEAD &&
	rc_check 0 --ancestry-path=side main~6..main &&
	rc_check 0 --boundary HEAD~3..HEAD &&
	rc_check 0 --reverse HEAD &&
	rc_check 0 --no-walk HEAD side &&
	rc_check 0 --simplify-merges HEAD &&
	rc_check 0 --simplify-by-decoration HEAD &&
	rc_check 0 --show-pulls HEAD -- s1.t &&
	rc_check 0 --missing=allow-any HEAD &&
	rc_check 0 --exclude-promisor-objects HEAD
'

test_expect_success 'other shapes of arguments decline' '
	rc_check 0 ^side &&
	rc_check 0 --left-right main...side side...main~1 &&
	rc_check 0 --left-right main...side main~2
'

test_expect_success 'an un-graphed tip is served from a live layer' '
	git checkout main &&
	test_commit fresh &&
	# HEAD (fresh) is not in the graph; the count must still be exact
	rc_check 1 HEAD &&
	# a graphed ancestor still fires
	rc_check 1 HEAD~1
'

test_expect_success 'no ancestry store falls back to the classic walk' '
	test_when_finished ancestry_write &&
	rm -f "$(ancestry_file)" &&
	rc_check 0 main
'

test_expect_success 'three-dot --left-right fires; two-dot and left/right-only decline' '
	# The symmetric fast path answers only a genuine three-dot A...B.
	rc_check 1 --left-right main...side &&
	# two queries: the merge base of A...B and the counts
	test "$(ancestry_stat two-modes.tr served)" = 2 &&
	# A two-dot A..B emits the same LEFT/RIGHT cmdline shape but A is
	# UNINTERESTING (its column is always 0), so it must decline.
	rc_check 0 --left-right main..side &&
	rc_check 0 --left-right side..main &&
	# --left-only/--right-only suppress a column, which the fast path does
	# not model, so they must decline too.
	rc_check 0 --left-right --left-only main...side &&
	rc_check 0 --left-right --right-only main...side
'

test_expect_success 'reads are off by default, on only when configured' '
	# readAncestry defaults to false; the setup enables it globally, and
	# dropping that lands back on the default
	rc_check 1 HEAD &&
	test_when_finished "git config --global commitGraph.readAncestry true" &&
	git config --global --unset commitGraph.readAncestry &&
	rc_check 0 HEAD
'

test_expect_success '--disk-usage keeps its output line (fast path stands aside)' '
	# the ancestry path can serve the count but not the disk-usage line,
	# so a request for both must take the classic path and print both
	rc_check 0 --disk-usage HEAD
'

test_expect_success 'storage-location filters decline (--unpacked, --no-kept-objects)' '
	git checkout main &&
	git repack -adq &&
	ancestry_write &&
	# The tip is graphed (the plain count fires) ...
	rc_check 1 HEAD &&
	# ... but with every object packed the walk counts zero commits under
	# --unpacked; the ancestry store cannot honor a storage-location filter, so
	# the fast path must decline rather than print wrong values.
	rc_check 0 --unpacked HEAD &&
	keep=$(ls .git/objects/pack/pack-*.pack | head -n 1) &&
	keep="${keep%.pack}.keep" &&
	test_when_finished "rm -f \"$keep\"" &&
	: >"$keep" &&
	rc_check 0 --no-kept-objects HEAD
'

test_expect_success 'counts under clock skew are exact' '
	# R lies below X, but the path from X to R goes through A1..A8, all
	# dated long before R: a date-ordered walk of x..main reaches R from
	# Q, and stops before the exclusion from X does, so it counts R, too.
	git init -b main skewcount &&
	(
		cd skewcount &&
		echo r >f &&
		echo x >g &&
		git add f g &&
		GIT_COMMITTER_DATE="@100 +0000" git commit -m R &&
		git checkout -b x &&
		for i in 1 2 3 4 5 6 7 8
		do
			echo a$i >g &&
			GIT_COMMITTER_DATE="@$((10 + i)) +0000" \
				git commit -am A$i || return 1
		done &&
		echo x2 >g &&
		GIT_COMMITTER_DATE="@300 +0000" git commit -am X &&
		git checkout main &&
		echo q >f &&
		GIT_COMMITTER_DATE="@200 +0000" git commit -am Q &&
		echo y >g &&
		GIT_COMMITTER_DATE="@400 +0000" git commit -am Y &&
		ancestry_write &&
		GIT_TRACE2_EVENT="$PWD/skew.tr" git rev-list --count x..main >actual &&
		echo 2 >expect &&
		test_cmp expect actual &&
		test "$(ancestry_stat skew.tr count)" = 1 &&
		rc_check 1 --left-right x...main &&
		printf "9\t2\n" >expect &&
		test_cmp expect two-modes.actual
	)
'

test_expect_success 'simplification knows which parents the excluded tips reach' '
	# X merges P1 and M and keeps P1s f. P1 lies below the excluded M, so
	# M is the only relevant parent of X, and X differs from it: X is
	# shown, however the range is spelled and however far the walk got.
	git init -b main simplify &&
	(
		cd simplify &&
		echo v0 >f &&
		echo x >g &&
		git add f g &&
		test_tick &&
		git commit -m root &&
		echo p1 >g &&
		test_tick &&
		git commit -am P1 &&
		echo m1 >g &&
		test_tick &&
		git commit -am m1 &&
		echo v1 >f &&
		test_tick &&
		git commit -am M &&
		git tag M &&
		git checkout -b side HEAD~2 &&
		test_tick &&
		git merge --no-ff --no-commit M &&
		echo v0 >f &&
		git add f &&
		git commit -m X &&
		echo a >g &&
		test_tick &&
		git commit -am A &&
		git tag A &&
		git checkout main &&
		echo b >g &&
		test_tick &&
		git commit -am B &&
		git tag B &&
		ancestry_write &&
		echo X >expect &&
		for range in "A...B" "^M A B" "A B ^M" "A ^M"
		do
			git log --format=%s $range -- f >actual &&
			test_cmp expect actual || return 1
		done
	)
'

test_expect_success 'walks under clock skew show no excluded commits' '
	# R lies below X, but the path from X to R goes through A1..A8, all
	# dated long before R: a date-ordered walk reaches R from Q, and
	# stops before the exclusion from X does.
	git init -b main skew &&
	(
		cd skew &&
		echo r >f &&
		echo x >g &&
		git add f g &&
		GIT_COMMITTER_DATE="@100 +0000" git commit -m R &&
		git checkout -b x &&
		for i in 1 2 3 4 5 6 7 8
		do
			echo a$i >g &&
			GIT_COMMITTER_DATE="@$((10 + i)) +0000" \
				git commit -am A$i || return 1
		done &&
		echo x2 >g &&
		GIT_COMMITTER_DATE="@300 +0000" git commit -am X &&
		git checkout main &&
		echo q >f &&
		GIT_COMMITTER_DATE="@200 +0000" git commit -am Q &&
		echo y >g &&
		GIT_COMMITTER_DATE="@400 +0000" git commit -am Y &&
		ancestry_write &&
		echo Q >expect &&
		git log --format=%s x..main -- f >actual &&
		test_cmp expect actual &&
		git log --topo-order --format=%s x..main -- f >actual &&
		test_cmp expect actual &&
		test_write_lines Y Q >expect &&
		git log --format=%s x..main >actual &&
		test_cmp expect actual
	)
'

test_expect_success 'the exact stop leaves --since to the date-based walk' '
	# --since marks O UNINTERESTING by its date, and that reaches P,
	# which the walk showed already, only through Q1 and Q2 below O.
	# The walk must go on to them instead of stopping once every
	# queued commit is excluded.
	git init since &&
	(
		cd since &&
		t=$(git write-tree) &&
		dag_since () {
			_date=$1 &&
			shift &&
			GIT_COMMITTER_DATE="@$((1000000000 + _date)) +0000" \
				git commit-tree $t "$@"
		} &&
		r=$(dag_since 100 -m R) &&
		p=$(dag_since 300 -m P -p $r) &&
		q2=$(dag_since 30 -m Q2 -p $p) &&
		q1=$(dag_since 40 -m Q1 -p $q2) &&
		o=$(dag_since 50 -m O -p $q1) &&
		c=$(dag_since 400 -m C -p $p) &&
		m=$(dag_since 500 -m M -p $c -p $o) &&
		git update-ref refs/heads/main $m &&
		ancestry_write &&
		git -c commitGraph.readAncestry=false log --format=%s \
			--since=@1000000200 ^$r $m >expect &&
		test_write_lines M C >expect.exact &&
		test_cmp expect.exact expect &&
		git log --format=%s --since=@1000000200 ^$r $m >actual &&
		test_cmp expect actual
	)
'

test_expect_success 'the store decides exclusion for many excluded tips' '
	# The skew history from above, plus 32 unrelated excluded tips:
	# the date-based walk shows R, which x reaches; the store does not.
	(
		cd skew &&
		git checkout -q --orphan other &&
		git rm -q -rf . &&
		test_commit_bulk --id=o 32 &&
		git checkout -q main &&
		ancestry_write &&
		git rev-list other >tips &&
		git -c commitGraph.readAncestry=false log --format=%s \
			x..main --not $(cat tips) >expect &&
		test_write_lines Y Q R >expect.leak &&
		test_cmp expect.leak expect &&
		test_write_lines Y Q >expect &&
		git log --format=%s x..main --not $(cat tips) >actual &&
		test_cmp expect actual
	)
'

test_expect_success 'a second walk with the roles swapped uses the same live layer' '
	# git cherry U H walks H..U first, then U..H; one live layer per
	# process must cover both U and H, which no stored layer covers.
	git init swap &&
	(
		cd swap &&
		test_commit_bulk --id=b 3 &&
		ancestry_write &&
		git checkout -q -b side &&
		test_commit s1 &&
		test_commit s2 &&
		git checkout -q - &&
		test_commit u1 &&
		git -c commitGraph.readAncestry=false cherry HEAD side >expect &&
		GIT_TRACE2_EVENT="$PWD/cherry.tr" git cherry HEAD side >actual &&
		test_cmp expect actual &&
		test_grep "\"key\":\"live-commits\"" cherry.tr &&
		test_grep ! "\"value\":\"uncovered\"" cherry.tr
	)
'

test_expect_success 'a live layer over too many shown tips covers the excluded ones' '
	(
		cd swap &&
		GIT_TRACE2_EVENT="$PWD/limit.tr" git \
			-c commitGraph.ancestryLiveLimit=2 cherry HEAD side >actual &&
		test_cmp expect actual &&
		test_grep "\"key\":\"live-commits\",\"value\":\"2\"" limit.tr
	)
'

test_expect_success 'range walks ask the store which commits they exclude' '
	# Without skew the walk shows the same commits either way; the
	# probe statistics tell that the store decided.
	git init -b main ranges &&
	(
		cd ranges &&
		test_commit r0 &&
		git checkout -q -b a &&
		test_commit a1 &&
		test_commit a2 &&
		git checkout -q -b c main &&
		test_commit c1 &&
		git checkout -q main &&
		test_commit m1 &&
		git merge -q --no-ff -m m2 a &&
		test_commit m3 &&
		ancestry_write &&
		for args in "a..main" "^a ^c main" "main --not a c" \
			    "a...main" "c..main -- a1.t"
		do
			ancestry_two_modes --kind=containment \
				rev-list $args || return 1
		done &&
		ancestry_two_modes --kind=containment \
			log --format=%s ^a ^c main -- m3.t
	)
'

test_done
