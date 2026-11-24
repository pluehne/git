#!/bin/sh

test_description='--merged/--no-merged filters via the commit-graph ancestry store'

. ./test-lib.sh
. "$TEST_DIRECTORY"/lib-ancestry.sh

GIT_TEST_COMMIT_GRAPH=0
GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS=0
GIT_TEST_COMMIT_GRAPH_ANCESTRY=0
export GIT_TEST_COMMIT_GRAPH GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS
export GIT_TEST_COMMIT_GRAPH_ANCESTRY

# Run the same filter with and without the store, which must answer it.
filter_check () {
	ancestry_two_modes --kind=containment "$@"
}

test_expect_success 'setup: graphed history with an ancestry store' '
	# reads default to off; these tests exercise them
	git config --global commitGraph.readAncestry true &&
	git init &&
	test_commit_bulk --id=c 20 &&
	git branch -M main &&
	git branch merged-side HEAD~10 &&
	git branch stray HEAD~15 &&
	git checkout stray &&
	test_commit stray1 &&
	test_commit stray2 &&
	git checkout main &&
	git branch old-tag-base HEAD~5 &&
	ancestry_write &&
	git commit-graph verify --ancestry
'

test_expect_success 'branch --merged matches the classic walk' '
	filter_check branch --merged main
'

test_expect_success 'branch --no-merged matches the classic walk' '
	filter_check branch --no-merged main
'

test_expect_success 'for-each-ref --merged matches the classic walk' '
	filter_check for-each-ref --format="%(refname)" --merged=main refs/heads/
'

test_expect_success 'tag --merged matches the classic walk' '
	git tag t-merged merged-side &&
	git tag t-stray stray &&
	filter_check tag --merged main &&
	filter_check tag --no-merged main
'

test_expect_success 'filter against a non-tip base matches the classic walk' '
	filter_check branch --merged old-tag-base &&
	filter_check branch --no-merged old-tag-base
'

test_expect_success 'tips born after the store are classified through a live layer' '
	git checkout -b fresh main &&
	test_commit fresh1 &&
	test_commit fresh2 &&
	git checkout main &&
	filter_check branch --merged fresh &&
	ancestry_live_fired two-modes.tr &&
	filter_check branch --no-merged fresh &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'a base born after the store is classified through a live layer' '
	git checkout -b newbase main &&
	test_commit nb1 &&
	git checkout main &&
	filter_check branch --merged newbase &&
	ancestry_live_fired two-modes.tr &&
	filter_check branch --no-merged newbase &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'several bases match the classic walk' '
	filter_check branch --merged merged-side --merged stray &&
	filter_check branch --no-merged merged-side --no-merged stray &&
	filter_check for-each-ref --format="%(refname)" \
		--merged=stray --merged=newbase --no-merged=merged-side refs/heads/
'

test_expect_success 'a base whose walk stops at an earlier base matches the classic walk' '
	git init cached &&
	(
		cd cached &&
		tree=$(git mktree </dev/null) &&
		tip=$(git commit-tree -m 1 $tree) &&
		for i in $(test_seq 2 40)
		do
			if test $((i % 5)) = 0
			then
				side=$(git commit-tree -p $tip -m s$i $tree) &&
				git update-ref refs/heads/s$i $side &&
				tip=$(git commit-tree -p $tip -p $side -m $i $tree)
			else
				tip=$(git commit-tree -p $tip -m $i $tree)
			fi &&
			if test $((i % 10)) = 0
			then
				git update-ref refs/w/$i $tip
			fi || return 1
		done &&
		git update-ref refs/heads/main $tip &&
		ancestry_write &&
		# Each base reaches the ones below it, through merges.
		filter_check for-each-ref --format="%(refname)" \
			--merged=refs/w/40 --merged=refs/w/30 \
			--merged=refs/w/20 --merged=refs/w/10 refs/heads/
	)
'

test_expect_success 'a base past the live layer limit falls back to the walk' '
	git checkout -b far main &&
	test_commit far1 &&
	test_commit far2 &&
	git checkout main &&
	test_config commitGraph.ancestryLiveLimit 1 &&
	ancestry_two_modes --walk --kind=containment \
		branch --merged main --merged far &&
	ancestry_two_modes --walk --kind=containment \
		branch --no-merged far
'

test_expect_success 'a base whose walk stops at a checkpoint keeps what it records' '
	# Only the checkpoint below main records that main reaches the side
	# branch; the probe must take it over, not just the walk above it.
	git init ckpt &&
	(
		cd ckpt &&
		test_commit base &&
		git checkout -q -b side &&
		test_commit s1 &&
		test_commit s2 &&
		git checkout -q - &&
		git merge -q --no-ff -m merge side &&
		test_commit_bulk --id=m 6 &&
		git branch -f other side~1 &&
		git -c commitGraph.ancestryCheckpointSpacing=2 \
			commit-graph write --reachable --ancestry --no-progress &&
		filter_check for-each-ref --format="%(refname)" \
			--merged=HEAD --merged=base refs/heads/ &&
		test_grep refs/heads/side two-modes.actual
	)
'

test_done
