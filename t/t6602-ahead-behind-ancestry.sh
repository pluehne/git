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
		# An un-graphed tip whose ref sorts AFTER refs/aaa/*, so the fast
		# path serves the graphed prefix and only then falls back on it. The
		# generation-number fallback accumulates into counts[], so without
		# resetting the partially written prefix it would double-count.
		git checkout -q -b tmp refs/aaa/tip &&
		test_commit fresh1 &&
		test_commit fresh2 &&
		git update-ref refs/aaa/zzz HEAD &&
		# A mixed batch serves the graphed pairs from the ancestry store
		# and walks only the un-graphed pair.
		ancestry_two_modes for-each-ref \
			--format="%(refname) %(ahead-behind:refs/aaa/root)" refs/aaa &&
		test "$(ancestry_stat two-modes.tr declined)" = 1
	)
'

test_expect_success PERL_TEST_HELPERS 'a bad ancestry checkpoint offset is rejected, not read out of bounds' '
	test_when_finished "rm -rf corrupt" &&
	git init corrupt &&
	(
		cd corrupt &&
		git config commitGraph.ancestryCheckpointSpacing 2 &&
		dag_linear cc 6 &&
		ancestry_write &&
		git commit-graph verify --ancestry &&
		# Corrupt the end offset of checkpoint 0 (the 4 bytes after its
		# walk index) to a wild value. The reader must reject the span
		# when it looks the checkpoint up, and fall back -- a bad offset
		# that slipped through would be an out-of-bounds read here.
		corrupt_chunk_file "$(ancestry_file)" FCKI 4 ffffffff &&
		ancestry_fixup_checksum &&
		ancestry_two_modes --walk for-each-ref \
			--format="%(ahead-behind:refs/cc/root)" refs/cc/tip
	)
'

test_expect_success 'paranoid commit lookups use a stale store for commits that exist' '
	git init paranoid &&
	(
		cd paranoid &&
		test_commit p1 &&
		test_commit p2 &&
		git checkout -q -b gone &&
		test_commit gone &&
		gone=$(git rev-parse gone) &&
		git checkout -q - &&
		test_commit p3 &&
		git commit-graph write --reachable --ancestry --no-progress &&
		# The commit graph and the store still list the deleted commit.
		git branch -D gone &&
		git tag -d gone &&
		rm .git/objects/$(test_oid_to_path $gone) &&
		GIT_COMMIT_GRAPH_PARANOIA=true &&
		export GIT_COMMIT_GRAPH_PARANOIA &&
		ancestry_two_modes --kind=containment merge-base --is-ancestor p1 p3 &&
		ancestry_two_modes for-each-ref --format="%(ahead-behind:p1)" refs/tags
	)
'

test_expect_success 'a tip pushed after the store write is served from a live layer' '
	git checkout -q -b fr-tip refs/lin/tip &&
	test_commit fr-one &&
	test_commit fr-two &&
	ancestry_two_modes for-each-ref \
		--format="%(ahead-behind:refs/lin/root)" refs/heads/fr-tip &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'one process builds one live layer, then leaves the walk to answer' '
	git init livestack &&
	(
		cd livestack &&
		test_commit base &&
		git commit-graph write --reachable --ancestry --no-progress &&
		git update-ref refs/x/one base &&
		git update-ref refs/x/two base &&
		git branch one base &&
		git branch two base &&
		git checkout -q one &&
		test_commit one &&
		git checkout -q two &&
		test_commit two &&
		# fetch checks each updated ref for a fast-forward on its own
		GIT_TRACE2_EVENT="$PWD/f.tr" git fetch --no-auto-gc --dry-run \
			--no-write-fetch-head . "+refs/heads/*:refs/x/*" &&
		test "$(ancestry_stat f.tr served_live)" = 1 &&
		test "$(ancestry_stat f.tr declined)" = 1
	)
'

test_expect_success 'a base pushed after the store write is served from a live layer' '
	ancestry_two_modes for-each-ref \
		--format="%(ahead-behind:refs/heads/fr-tip)" refs/lin/root &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'two uncovered endpoints count exactly' '
	git checkout -q -b fr-other refs/lin/c2 &&
	test_commit fr-three &&
	ancestry_two_modes for-each-ref \
		--format="%(ahead-behind:refs/heads/fr-tip)" refs/heads/fr-other &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'a live layer over its limit falls back to the walk' '
	ancestry_two_modes --walk -c commitGraph.ancestryLiveLimit=1 \
		for-each-ref --format="%(ahead-behind:refs/lin/root)" \
		refs/heads/fr-tip
'

test_expect_success 'the live layer limit counts uncovered tips' '
	git branch -f fr-left refs/lin/tip &&
	git branch -f fr-right refs/lin/tip &&
	git checkout -q fr-left &&
	test_commit fr-left-one &&
	git checkout -q fr-right &&
	test_commit fr-right-one &&
	ancestry_two_modes --walk -c commitGraph.ancestryLiveLimit=1 \
		for-each-ref --format="%(ahead-behind:refs/lin/root)" \
		refs/heads/fr-left refs/heads/fr-right &&
	ancestry_two_modes -c commitGraph.ancestryLiveLimit=2 \
		for-each-ref --format="%(ahead-behind:refs/lin/root)" \
		refs/heads/fr-left refs/heads/fr-right &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'trace2 reports store statistics' '
	git for-each-ref refs/lin >refs &&
	served=$(( $(wc -l <refs) )) &&
	GIT_TRACE2_EVENT="$PWD/stats.tr" git for-each-ref \
		--format="%(ahead-behind:refs/lin/root)" refs/lin &&
	test "$(ancestry_stat stats.tr served)" = "$served" &&
	test "$(ancestry_stat stats.tr ahead_behind)" = "$served" &&
	test "$(ancestry_stat stats.tr declined)" = 0
'

test_expect_success 'git ahead-behind compares to HEAD by default' '
	git init ab-default &&
	(
		cd ab-default &&
		git checkout -q -b main &&
		test_commit d1 &&
		test_commit d2 &&
		git checkout -q -b topic d1 &&
		test_commit d3 &&
		git checkout -q main &&
		ancestry_write &&
		cat >expect <<-\EOF &&
		topic 1 1
		d2 0 0
		EOF
		ancestry_two_modes --kind=ahead_behind ahead-behind topic d2 &&
		test_cmp expect two-modes.actual
	)
'

test_done
