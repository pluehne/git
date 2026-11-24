#!/bin/sh

test_description='ancestry-store merge bases: git merge-base with and without the store'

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

test_expect_success 'merge bases of every topology against one base equal the walk' '
	for base in refs/lin/root refs/xx/t1 refs/oct/t1 refs/dis/t1
	do
		mb_each --served $base refs/lin refs/xx refs/oct refs/dis ||
		return 1
	done
'

test_expect_success 'random DAG merge bases equal the walk over many pairs' '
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
			mb_each --served refs/rd/$base refs/rd || return 1
		done &&
		ancestry_two_modes --kind=merge_base \
			merge-base --all refs/rd/m1 refs/rd/m2 &&
		ancestry_two_modes --kind=merge_base \
			merge-base --all refs/rd/t1 refs/rd/t2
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
		ancestry_two_modes --walk merge-base --all \
			refs/cc/root refs/cc/tip
	)
'

test_expect_success 'ancestry merge bases match the classic walk' '
	git init mbdag &&
	(
		cd mbdag &&
		# criss-cross: two incomparable merge bases; octopus: three;
		# two unrelated linear histories: none.
		dag_crisscross x &&
		dag_octopus o &&
		dag_linear la 3 &&
		dag_linear lb 3 &&
		ancestry_write &&
		for pair in "refs/x/t1 refs/x/t2" "refs/o/t1 refs/o/t2" \
			    "refs/la/tip refs/lb/tip" "refs/x/t1 refs/x/m1" \
			    "refs/x/m1 refs/x/m1"
		do
			set -- $pair &&
			ancestry_two_modes --kind=merge_base \
				merge-base --all "$1" "$2" || return 1
		done &&
		git -c commitGraph.readAncestry=false merge-base --all refs/x/t1 refs/x/t2 >cc.classic &&
		test_line_count = 2 cc.classic &&
		git -c commitGraph.readAncestry=false merge-base --all refs/o/t1 refs/o/t2 >oct.classic &&
		test_line_count = 3 oct.classic
	)
'

test_expect_success 'merge-base without --all prints the newest merge base' '
	(
		cd mbdag &&
		for pair in "refs/x/t1 refs/x/t2" "refs/o/t1 refs/o/t2"
		do
			set -- $pair &&
			git -c commitGraph.readAncestry=false \
				merge-base --all "$1" "$2" >all &&
			git log --no-walk=sorted --format=%H --stdin <all >by-date &&
			head -n 1 by-date >expect &&
			rm -f single.tr &&
			GIT_TRACE2_EVENT="$PWD/single.tr" \
				git merge-base "$1" "$2" >actual &&
			ancestry_fired single.tr &&
			test_cmp expect actual || return 1
		done
	)
'

test_expect_success 'many merge bases are all found' '
	git init mbmany &&
	(
		cd mbmany &&
		tree=$(git mktree </dev/null) &&
		for i in $(test_seq 20)
		do
			git commit-tree -m root$i $tree >>roots || return 1
		done &&
		a=$(git commit-tree -m a $(sed "s/^/-p /" roots) $tree) &&
		b=$(git commit-tree -m b $(sort -r roots | sed "s/^/-p /") $tree) &&
		git update-ref refs/heads/a $a &&
		git update-ref refs/heads/b $b &&
		git commit-graph write --reachable --ancestry --no-progress &&
		sort roots >expect &&
		GIT_TRACE2_EVENT="$PWD/many.tr" git merge-base --all a b >actual &&
		test "$(ancestry_stat many.tr merge_base)" -gt 0 &&
		sort actual >actual.sorted &&
		test_cmp expect actual.sorted
	)
'

test_expect_success 'merge-base candidates that a merge base reaches are dropped' '
	git init mbdrop &&
	(
		cd mbdrop &&
		test_commit r &&
		git checkout -q -b zside &&
		test_commit z &&
		git checkout -q -b xside r &&
		test_commit p &&
		git merge -q --no-ff -m x zside &&
		git tag x &&
		git checkout -q -b yside r &&
		test_commit y &&
		git checkout -q -b a x &&
		git merge -q --no-ff -m a yside &&
		git checkout -q -b b yside &&
		git merge -q --no-ff -m b x &&
		git commit-graph write --reachable --ancestry --no-progress &&
		# x and y are the merge bases; z and p, below x, are not
		git rev-parse x y | sort >expect &&
		GIT_TRACE2_EVENT="$PWD/drop.tr" git merge-base --all a b >actual &&
		test "$(ancestry_stat drop.tr merge_base)" -gt 0 &&
		sort actual >actual.sorted &&
		test_cmp expect actual.sorted
	)
'

test_expect_success 'merge bases tied on committer date come in object ID order' '
	git init mbtie &&
	(
		cd mbtie &&
		tree=$(git mktree </dev/null) &&
		r=$(GIT_COMMITTER_DATE="@1000000000 +0000" git commit-tree -m r $tree) &&
		x=$(GIT_COMMITTER_DATE="@2000000000 +0000" git commit-tree -m x -p $r $tree) &&
		y=$(GIT_COMMITTER_DATE="@2000000000 +0000" git commit-tree -m y -p $r $tree) &&
		# the base with the higher ID in an older layer, on an older chain
		printf "%s\n" $x $y | sort >expect &&
		git update-ref refs/heads/older $(tail -n 1 expect) &&
		git commit-graph write --reachable --split=no-merge --no-ancestry \
			--no-progress &&
		a=$(GIT_COMMITTER_DATE="@3000000000 +0000" git commit-tree -m a -p $x -p $y $tree) &&
		b=$(GIT_COMMITTER_DATE="@3000000000 +0000" git commit-tree -m b -p $y -p $x $tree) &&
		git update-ref refs/heads/a $a &&
		git update-ref refs/heads/b $b &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		head -n 1 expect >expect.first &&
		for args in "a b" "b a"
		do
			GIT_TRACE2_EVENT="$PWD/tie.tr" git merge-base --all $args >actual &&
			test "$(ancestry_stat tie.tr merge_base)" -gt 0 &&
			test_cmp expect actual &&
			git merge-base $args >actual &&
			test_cmp expect.first actual || return 1
		done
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
		ancestry_two_modes --kind=merge_base merge-base --all p1 p3 &&
		# Naming the deleted commit fails with the store as without.
		test_must_fail git merge-base --all p1 $gone &&
		test_must_fail git -c commitGraph.readAncestry=false \
			merge-base --all p1 $gone
	)
'

test_expect_success 'paranoid commit lookups do not return a missing merge base' '
	git init paranoid-base &&
	(
		cd paranoid-base &&
		test_commit base &&
		test_commit x &&
		git checkout -q -b side base &&
		test_commit y &&
		git commit-graph write --reachable --ancestry --no-progress &&
		rm .git/objects/$(test_oid_to_path $(git rev-parse base)) &&
		GIT_TRACE2_EVENT="$PWD/missing.tr" GIT_COMMIT_GRAPH_PARANOIA=true \
			test_might_fail git merge-base --all x y 2>err &&
		test_grep "\"key\":\"merge-base\",\"value\":\"missing\"" missing.tr &&
		test_grep "exists in commit-graph but not in the object database" err
	)
'

test_expect_success 'a tip pushed after the store write is served from a live layer' '
	git checkout -q -b fr-tip refs/lin/tip &&
	test_commit fr-one &&
	test_commit fr-two &&
	ancestry_two_modes --kind=merge_base \
		merge-base --all refs/heads/fr-tip refs/lin/root &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'one process builds one live layer, then leaves the walk to answer' '
	git init livestack &&
	(
		cd livestack &&
		test_commit base &&
		git commit-graph write --reachable --ancestry --no-progress &&
		for b in one two three
		do
			git checkout -q -b $b base &&
			test_commit $b || return 1
		done &&
		# --octopus asks for the merge bases of one pair after another
		ancestry_two_modes merge-base --octopus one two three &&
		test "$(ancestry_stat two-modes.tr served_live)" = 1 &&
		test "$(ancestry_stat two-modes.tr declined)" = 1
	)
'

test_expect_success 'a base pushed after the store write is served from a live layer' '
	ancestry_two_modes --kind=merge_base \
		merge-base --all refs/lin/root refs/heads/fr-tip &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'two uncovered endpoints get exact merge bases' '
	git checkout -q -b fr-other refs/lin/c2 &&
	test_commit fr-three &&
	ancestry_two_modes --kind=merge_base \
		merge-base --all refs/heads/fr-other refs/heads/fr-tip &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'a live layer over its limit falls back to the walk' '
	ancestry_two_modes --walk -c commitGraph.ancestryLiveLimit=1 \
		merge-base --all refs/lin/root refs/heads/fr-tip
'

test_expect_success 'the live layer limit counts uncovered tips' '
	git branch -f fr-left refs/lin/tip &&
	git branch -f fr-right refs/lin/tip &&
	git checkout -q fr-left &&
	test_commit fr-left-one &&
	git checkout -q fr-right &&
	test_commit fr-right-one &&
	ancestry_two_modes --walk -c commitGraph.ancestryLiveLimit=1 \
		merge-base --all refs/heads/fr-left refs/heads/fr-right &&
	ancestry_two_modes -c commitGraph.ancestryLiveLimit=2 \
		merge-base --all refs/heads/fr-left refs/heads/fr-right &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'merge-base is served when one endpoint is fresh' '
	ancestry_two_modes merge-base refs/heads/fr-tip refs/lin/root &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'merge-base serves two fresh endpoints with disjoint histories' '
	ancestry_two_modes merge-base refs/heads/fr-tip refs/heads/fr-other &&
	ancestry_live_fired two-modes.tr
'

test_expect_success 'a merge base born after the store write is found in a live layer' '
	test_when_finished "rm -rf fmb" &&
	git init fmb &&
	(
		cd fmb &&
		git checkout -q -b trunk &&
		test_commit m1 &&
		test_commit m2 &&
		git commit-graph write --reachable --ancestry --no-progress &&
		test_commit nb &&
		git checkout -q -b wing-a &&
		test_commit wa &&
		git checkout -q -b wing-b trunk &&
		test_commit wb &&
		ancestry_two_modes merge-base wing-a wing-b &&
		git rev-parse nb >mb.expect &&
		test_cmp mb.expect two-modes.actual &&
		ancestry_live_fired two-modes.tr
	)
'

test_expect_success 'mixed covered and live merge bases stay set-exact' '
	test_when_finished "rm -rf fmix" &&
	git init fmix &&
	(
		cd fmix &&
		git checkout -q -b trunk &&
		test_commit m1 &&
		git branch side &&
		test_commit m2 &&
		git checkout -q side &&
		test_commit s1 &&
		git commit-graph write --reachable --ancestry --no-progress &&
		git checkout -q trunk &&
		test_commit n1 &&
		git checkout -q -b wing-a &&
		git merge -q -m wa side &&
		git checkout -q -b wing-b n1 &&
		git merge -q -m wb side &&
		git -c commitGraph.readAncestry=false \
			merge-base --all wing-a wing-b >mb.classic.raw &&
		sort mb.classic.raw >mb.classic &&
		GIT_TRACE2_EVENT="$PWD/fmix.tr" git -c commitGraph.readAncestry=true \
			merge-base --all wing-a wing-b >mb.fast.raw &&
		sort mb.fast.raw >mb.fast &&
		test_cmp mb.classic mb.fast &&
		test_line_count = 2 mb.fast &&
		ancestry_live_fired fmix.tr
	)
'

test_expect_success 'trace2 reports store statistics' '
	for ref in $(git for-each-ref --format="%(refname)" refs/lin)
	do
		rm -f stats.tr &&
		GIT_TRACE2_EVENT="$PWD/stats.tr" \
			git merge-base --all refs/lin/root $ref >/dev/null &&
		test "$(ancestry_stat stats.tr served)" = 1 &&
		test "$(ancestry_stat stats.tr merge_base)" = 1 &&
		test "$(ancestry_stat stats.tr declined)" = 0 || return 1
	done
'

test_done
