#!/bin/sh

test_description='ancestry-store ahead/behind, rev-list --left-right, and ancestor checks'

. ./test-lib.sh
. "$TEST_DIRECTORY"/lib-chunk.sh
. "$TEST_DIRECTORY"/lib-ancestry.sh

# Take full control of when the commit-graph (and its ancestry store) is written.
GIT_TEST_COMMIT_GRAPH=0
GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS=0
GIT_TEST_COMMIT_GRAPH_ANCESTRY=0
export GIT_TEST_COMMIT_GRAPH GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS
export GIT_TEST_COMMIT_GRAPH_ANCESTRY

# Several minimal topologies in one repo, each under its own refs/<ns>/ prefix,
# then a single ancestry store covering them all.
test_expect_success 'setup topologies and write the ancestry store' '
	# reads default to off; these tests exercise them
	git config --global commitGraph.readAncestry true &&
	git init &&
	test_commit base0 &&
	dag_linear lin 6 &&
	dag_crisscross xx &&
	dag_octopus oct &&
	dag_disjoint dis &&
	git commit-graph write --reachable --ancestry --no-progress &&
	ancestry_exists
'

test_expect_success 'linear ahead/behind equals the walk and fires the fast path' '
	assert_ab_equiv refs/lin/root refs/lin
'

test_expect_success 'criss-cross (two merge bases) ahead/behind equals the walk' '
	assert_ab_equiv refs/xx/t1 refs/xx
'

test_expect_success 'octopus (three merge bases) ahead/behind equals the walk' '
	assert_ab_equiv refs/oct/t1 refs/oct
'

test_expect_success 'disjoint histories (no common ancestor) ahead/behind' '
	assert_ab_equiv refs/dis/t1 refs/dis
'

test_expect_success 'a batch spanning every topology against one base' '
	assert_ab_equiv refs/lin/tip refs/lin refs/xx refs/oct refs/dis
'

test_expect_success 'rev-list --count --left-right equals the walk and fires' '
	assert_lr_equiv refs/lin/tip refs/xx/t1 &&
	assert_lr_equiv refs/xx/t1 refs/xx/t2 &&
	assert_lr_equiv refs/oct/t1 refs/oct/t2 &&
	assert_lr_equiv refs/dis/t1 refs/dis/t2
'

test_expect_success 'symmetric-difference edge cases (self, strict ancestor)' '
	assert_lr_equiv refs/lin/tip refs/lin/tip &&
	assert_lr_equiv refs/lin/root refs/lin/tip
'

test_expect_success 'counts against an upstream come from the store' '
	git branch -f track-xx refs/xx/t1 &&
	git branch -f up-xx refs/xx/t2 &&
	git branch --set-upstream-to=up-xx track-xx &&
	ancestry_two_modes --kind=count for-each-ref \
		--format="%(refname) %(upstream:track)" refs/heads/track-xx &&
	test_when_finished "git checkout -q -" &&
	git checkout -q track-xx &&
	ancestry_two_modes --kind=count \
		status --porcelain=v2 --branch --untracked-files=no &&
	test_grep "^# branch.ab +2 -2" two-modes.actual
'

test_expect_success 'ancestor checks come from the store' '
	ancestry_two_modes --kind=containment \
		merge-base --is-ancestor refs/lin/root refs/lin/tip &&
	ancestry_two_modes --kind=containment \
		merge-base --is-ancestor refs/lin/tip refs/lin/root &&
	ancestry_two_modes --kind=containment \
		merge-base --is-ancestor refs/xx/t1 refs/xx/t2 &&
	ancestry_two_modes --kind=containment \
		merge-base --is-ancestor refs/xx/a refs/xx/t2 &&
	ancestry_two_modes --kind=containment \
		merge-base --is-ancestor refs/dis/t1 refs/dis/t2
'

test_expect_success 'ancestor checks stop early or read one checkpoint chain' '
	git init anc-checkpoint &&
	(
		cd anc-checkpoint &&
		test_commit base &&
		git branch -M main &&
		git checkout -q -b side &&
		test_commit s1 &&
		test_commit s2 &&
		test_commit s3 &&
		git checkout -q main &&
		test_commit m0 &&
		git merge -q --no-ff -m merge side &&
		git tag merge &&
		test_commit_bulk 12 &&
		git checkout -q side &&
		test_commit s4 &&
		git checkout -q main &&
		git -c commitGraph.ancestryCheckpointSpacing=2 \
			commit-graph write --reachable --ancestry --no-progress &&
		# on the walk path, and in the merge-delta of the walk
		ancestry_two_modes --kind=containment \
			merge-base --is-ancestor merge main &&
		ancestry_two_modes --kind=containment \
			merge-base --is-ancestor s3 merge &&
		# only in the side chain of a checkpoint below main
		ancestry_two_modes --kind=containment \
			merge-base --is-ancestor s2 main &&
		ancestry_two_modes --kind=containment \
			merge-base --is-ancestor s4 main
	)
'

test_expect_success 'an un-graphed tip falls back to the walk' '
	git checkout -q -b fresh refs/lin/tip &&
	test_commit ungraphed &&
	ancestry_two_modes --walk -c commitGraph.ancestryLiveLimit=0 \
		for-each-ref --format="%(ahead-behind:refs/lin/root)" \
		refs/heads/fresh
'

test_expect_success 'random DAG ahead/behind equals the walk over many pairs' '
	test_when_finished "rm -rf fuzz" &&
	git init fuzz &&
	(
		cd fuzz &&
		test_commit seedbase &&
		random_dag 1234 60 &&
		git commit-graph write --reachable --ancestry --no-progress &&
		ancestry_exists &&
		for base in c0 c20 c37 c59 m1 t2
		do
			assert_ab_equiv refs/rd/$base refs/rd || return 1
		done
	)
'

test_expect_success 'served refs before a declining ref are not double-counted' '
	test_when_finished "rm -rf batch" &&
	git init batch &&
	(
		cd batch &&
		git config commitGraph.ancestryLiveLimit 0 &&
		test_commit b0 &&
		dag_linear aaa 5 &&
		git commit-graph write --reachable --ancestry --no-progress &&
		# An un-graphed tip whose ref sorts AFTER refs/aaa/*, so the store
		# answers the graphed pairs before it declines the last one. The
		# walk then answers every pair, and must not add to the counts
		# that the store filled in.
		git checkout -q -b tmp refs/aaa/tip &&
		test_commit fresh1 &&
		test_commit fresh2 &&
		git update-ref refs/aaa/zzz HEAD &&
		ancestry_two_modes --walk for-each-ref \
			--format="%(refname) %(ahead-behind:refs/aaa/root)" refs/aaa &&
		test "$(ancestry_stat two-modes.tr declined)" = 1
	)
'

test_done
