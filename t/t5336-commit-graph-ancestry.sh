#!/bin/sh

test_description='commit-graph ancestry store: builder, format, split'

. ./test-lib.sh
. "$TEST_DIRECTORY"/lib-chunk.sh
. "$TEST_DIRECTORY"/lib-ancestry.sh

# Take full control of when graphs (and the ancestry store) are written.
GIT_TEST_COMMIT_GRAPH=0
GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS=0
export GIT_TEST_COMMIT_GRAPH GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS

graphdir=".git/objects/info/commit-graphs"

# --- config and the write switch ----------------------------------------------

# A small linear history whose HEAD is a graphed commit, so the ancestry store
# covers the default branch.
test_expect_success 'setup linear repo and write ancestry store' '
	git init &&
	test_commit c1 &&
	test_commit c2 &&
	test_commit c3 &&
	test_commit c4 &&
	ancestry_write &&
	ancestry_exists
'

test_expect_success 'a full rebuild is byte-identical' '
	cp "$(ancestry_file)" saved-ancestry-file &&
	rm -f "$(ancestry_file)" &&
	ancestry_write_trace "$PWD/rebuild.tr" &&
	test "$(ancestry_build_path "$PWD/rebuild.tr")" = full &&
	test_cmp saved-ancestry-file "$(ancestry_file)"
'

test_expect_success 'the build and the write report progress' '
	rm -f "$(ancestry_file)" &&
	GIT_PROGRESS_DELAY=0 git commit-graph write --reachable --ancestry \
		--progress 2>err &&
	test_grep "Computing ancestry vectors: 100% (4/4)" err &&
	test_grep "Writing ancestry store: 100% (16/16)" err
'

# --- builder corner cases -----------------------------------------------------

test_expect_success 'unborn HEAD still builds an ancestry store' '
	git init unborn &&
	(
		cd unborn &&
		# create commits on a side branch, leave HEAD pointing at an
		# unborn branch so resolve_default_branch_commit finds nothing.
		git checkout -b work &&
		test_commit u1 &&
		test_commit u2 &&
		test_commit u3 &&
		git symbolic-ref HEAD refs/heads/nope &&
		ancestry_write &&
		ancestry_exists
	)
'

test_expect_success PERL_TEST_HELPERS,TIME_IS_64BIT,TIME_T_IS_64BIT \
	'the builder skips a trusted split base with non-monotonic generations' '
	git init nonmono &&
	(
		cd nonmono &&
		overflow_epoch=$((1 << 32)) &&
		test_commit --date "@$overflow_epoch +0000" future &&
		test_commit --date "2005-01-01 00:00:00 +0000" middle &&
		test_commit --date "2005-01-02 00:00:00 +0000" tip &&
		git commit-graph write --reachable --split=no-merge --no-progress &&
		base_layer=$(ls "$graphdir"/graph-*.graph) &&
		corrupt_chunk_file "$base_layer" GDA2 \
			$(( $(ancestry_graph_pos middle) * 4 )) "00000000" &&
		test_must_fail git commit-graph verify --shallow 2>vererr &&
		# now trigger the ancestry build over the trusted, inconsistent base
		test_commit --date "2005-01-03 00:00:00 +0000" top &&
		rm -f "$(ancestry_file)" &&
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress 2>writeerr &&
		# build skipped: no ancestry store, write still succeeded, reason on stderr
		! ancestry_exists &&
		test_grep "generation numbers out of order" writeerr &&
		test_grep "ancestry store could not be written" writeerr
	)
'

test_expect_success 'generation v1 graph builds no ancestry store' '
	git init genv1 &&
	(
		cd genv1 &&
		test_commit g1 &&
		test_commit g2 &&
		git -c commitGraph.generationVersion=1 \
			commit-graph write --reachable --ancestry --no-progress 2>err &&
		test_grep "lacks corrected commit dates" err &&
		test_line_count = 1 err &&
		! ancestry_exists
	)
'

test_expect_success PERL_TEST_HELPERS 'a corrupt commit-graph gets no store, and the write succeeds' '
	git init corruptgraph &&
	(
		cd corruptgraph &&
		test_commit g1 &&
		test_commit g2 &&
		test_commit g3 &&
		git commit-graph write --reachable --split --no-ancestry \
			--no-progress &&
		layer=$(ls $graphdir/graph-*.graph) &&
		chmod u+w "$layer" &&
		# Point the first parent of g2 past the end of the graph.
		rawsz=$(test_oid rawsz) &&
		pos=$(ancestry_graph_pos g2) &&
		corrupt_chunk_file "$layer" CDAT $(( pos * (rawsz + 16) + rawsz )) \
			00000063 &&
		# Adding no commits parses none, but builds the store.
		git commit-graph write --stdin-commits --split=no-merge \
			--ancestry --no-progress </dev/null 2>err &&
		test_grep "the commit-graph is corrupt" err &&
		! ancestry_exists
	)
'

test_expect_success 'an empty repo skips the ancestry write gracefully' '
	git init emptyrepo &&
	(
		cd emptyrepo &&
		git commit-graph write --reachable --ancestry --no-progress 2>err &&
		test_must_be_empty err &&
		! ancestry_exists
	)
'

# --- store structure: chains, checkpoints, merge-deltas -----------------------
#
# A full --ancestry build writes the ancestry store. Its CHAIN table
# records, per commit position, the ID of its chain (dense, in the order the
# chains were started) and its 1-based position on that chain.

test_expect_success 'a full ancestry build writes a verifiable ancestry store' '
	git init full &&
	(
		cd full &&
		test_commit q1 &&
		test_commit q2 &&
		git branch -M main &&
		git checkout -b topic q1 &&
		test_commit t1 &&
		git checkout main &&
		git merge --no-ff -m merge topic &&
		test_commit q3 &&
		ancestry_write &&
		ancestry_exists
	)
'

test_expect_success 'walks follow the parent with the most ancestors' '
	git init walkparent &&
	(
		cd walkparent &&
		test_commit w1 &&
		git branch -M main &&
		git checkout -b side &&
		test_commit s1 &&
		git checkout main &&
		test_commit w2 &&
		test_commit w3 &&
		test_commit w4 &&
		git checkout side &&
		git merge --no-ff -m "merge main" main &&
		ancestry_write &&
		# The merge has no children and main has no other child, so a
		# walk from the merge continues into main, its second parent.
		mpos=$(ancestry_graph_pos side) &&
		ppos=$(ancestry_graph_pos main) &&
		test "$(ancestry_walk_index "$ppos")" = \
			"$(( $(ancestry_walk_index "$mpos") + 1 ))"
	)
'

test_expect_success 'a root commit starts the first chain at position 1' '
	git init root &&
	(
		cd root &&
		test_commit z1 &&
		test_commit z2 &&
		git branch -M main &&
		git checkout -b side z1 &&
		test_commit s1 &&
		git checkout main &&
		git merge --no-ff -m merge side &&
		ancestry_write &&
		# A root can extend no chain, so it is the tail of its own chain
		# at position 1. Chains are numbered in creation order, so the
		# only root starts chain 0. Positions are assigned
		# lexicographically by oid within the layer, so the root sits at
		# the rank of its oid among all graphed commits.
		root=$(git rev-list --max-parents=0 --all) &&
		pos=$(ancestry_graph_pos "$root") &&
		set -- $(ancestry_chain_entry "$pos") &&
		test "$1" = 0 &&
		test "$2" = 1
	)
'

test_expect_success 'a commit continues a chain end it reaches' '
	git init chain-end &&
	(
		cd chain-end &&
		test_commit e1 &&
		git branch -M main &&
		git checkout -b side &&
		test_commit e2 &&
		git checkout main &&
		test_commit e3 &&
		git merge --no-ff -m e4 side &&
		test_commit e5 &&
		git checkout -b fork HEAD^ &&
		test_commit e6 &&
		git checkout main &&
		git merge --no-ff -m e7 fork &&
		ancestry_write &&
		# e5 continues the chain of the merge e4, so e6, forking from
		# e4 after it, continues a chain that e4 reaches instead of
		# starting one.
		set -- $(ancestry_chain_entry $(ancestry_graph_pos e6)) &&
		test "$2" -gt 1
	)
'

test_expect_success 'the main line keeps its chain past a side branch' '
	git init chain-keep &&
	(
		cd chain-keep &&
		test_commit k1 &&
		git branch -M main &&
		git checkout -b side &&
		test_commit k2 &&
		git checkout main &&
		test_commit k3 &&
		test_commit k4 &&
		ancestry_write &&
		# k2 comes first, but the chain of k1 is kept for k3, whose
		# first-parent line goes on longer.
		set -- $(ancestry_chain_entry $(ancestry_graph_pos k1)) &&
		chain=$1 &&
		set -- $(ancestry_chain_entry $(ancestry_graph_pos k3)) &&
		test "$1 $2" = "$chain 2"
	)
'

test_expect_success 'a merge continues the chain of the branch it merges' '
	git init chain-merge &&
	(
		cd chain-merge &&
		test_commit m1 &&
		git branch -M main &&
		git checkout -b side &&
		test_commit m2 &&
		git checkout main &&
		test_commit m3 &&
		git merge --no-ff -m m4 side &&
		ancestry_write &&
		set -- $(ancestry_chain_entry $(ancestry_graph_pos side)) &&
		chain=$1 &&
		set -- $(ancestry_chain_entry $(ancestry_graph_pos main)) &&
		test "$1 $2" = "$chain 2"
	)
'

test_expect_success 'the default branch keeps its chain past a longer branch' '
	git init chain-tier &&
	(
		cd chain-tier &&
		test_commit t1 &&
		git branch -M main &&
		git checkout -b side &&
		test_commit t2 &&
		test_commit t3 &&
		test_commit t4 &&
		git checkout main &&
		test_commit t5 &&
		ancestry_write &&
		# The first-parent line of side goes on longer, but HEAD
		# reaches t5, so the chain of t1 is kept for it.
		set -- $(ancestry_chain_entry $(ancestry_graph_pos t1)) &&
		chain=$1 &&
		set -- $(ancestry_chain_entry $(ancestry_graph_pos t5)) &&
		test "$1 $2" = "$chain 2"
	)
'

setup_merge_deltas () {
	git init "$1" &&
	(
		cd "$1" &&
		git config commitGraph.ancestryCheckpointSpacing 1024 &&
		test_commit w1 &&
		test_commit w2 &&
		git branch -M main &&
		git checkout -b mdside w1 &&
		test_commit ms1 &&
		git checkout -b mdsideb w1 &&
		test_commit msb1 &&
		git checkout main &&
		git merge --no-ff -m merge1 mdside mdsideb &&
		test_commit w3 &&
		git checkout -b mdside2 w2 &&
		test_commit ms2 &&
		git checkout -b mdside2b w2 &&
		test_commit msb2 &&
		git checkout main &&
		git merge --no-ff -m merge2 mdside2 mdside2b &&
		ancestry_write
	)
}

test_expect_success 'the store carries checkpoint and merge-delta chunks' '
	setup_merge_deltas md &&
	(
		cd md &&
		ancestry_header &&
		test "$AH_K" = 1024 &&
		test "$AH_NCK" = 0 &&
		test "$AH_NUM_MERGE_DELTAS" = 2
	)
'

test_expect_success 'a history over the payload budget is declined' '
	git init toowide &&
	(
		cd toowide &&
		test_commit tw1 &&
		git branch -M main &&
		git checkout -b twside &&
		test_commit tw2 &&
		git checkout -b twsideb tw1 &&
		test_commit tw3 &&
		git checkout main &&
		test_commit tw1b &&
		git merge -m merge twside twsideb &&
		# The merge-delta of the octopus exceeds a budget of one byte.
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_PAYLOAD_BUDGET=1 GIT_TRACE2_EVENT="$PWD/w.json" \
			git commit-graph write --reachable --split=no-merge \
				--ancestry --no-progress 2>err &&
		test_grep "the history is too wide" err &&
		test_grep "\"key\":\"write-fallback\",\"value\":\"too-wide\"" w.json &&
		! ancestry_exists &&
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress &&
		ancestry_exists
	)
'

test_expect_success 'a merge that adds nothing has no merge-delta' '
	git init emptymd &&
	(
		cd emptymd &&
		test_commit e1 &&
		test_commit e2 &&
		# The second parent is already an ancestor of the first, and the
		# own chain position of the merge comes from the CHAIN table, so
		# the merge needs no merge-delta.
		merge=$(git commit-tree -p e2 -p e1 -m redundant HEAD^{tree}) &&
		git update-ref refs/heads/redundant $merge &&
		ancestry_write &&
		ancestry_header &&
		test "$AH_NUM_MERGE_DELTAS" = 0
	)
'

# --- split graphs -------------------------------------------------------------

test_expect_success 'ancestry store over a multi-layer chain is correct' '
	git init splitrepo &&
	(
		cd splitrepo &&
		test_commit s1 &&
		git commit-graph write --reachable --split=no-merge --no-progress &&
		test_commit s2 &&
		test_commit s3 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_line_count = 2 "$graphdir/commit-graph-chain" &&
		ancestry_exists
	)
'

# --- operational --------------------------------------------------------------

test_expect_success 'a store directory that cannot be created fails only the store' '
	git init nodir &&
	(
		cd nodir &&
		test_commit nd1 &&
		# A monolithic graph keeps its store in commit-graphs/, which
		# a file now blocks.
		>.git/objects/info/commit-graphs &&
		GIT_TRACE2_EVENT="$PWD/nd.tr" git commit-graph write \
			--reachable --ancestry --no-progress 2>err &&
		test_grep "unable to create leading directories" err &&
		test_grep "its file could not be written" err &&
		test_grep "\"key\":\"write-fallback\",\"value\":\"unwritable\"" nd.tr &&
		test_path_is_file .git/objects/info/commit-graph &&
		git commit-graph verify
	)
'

# --- configuration ------------------------------------------------------------

test_expect_success 'commitGraph.ancestryCheckpointSpacing sets the checkpoint spacing' '
	git init ckcfg &&
	(
		cd ckcfg &&
		dag_linear cs 30 &&
		# config sets K on the next write ...
		git -c commitGraph.ancestryCheckpointSpacing=8 \
			commit-graph write --reachable --ancestry --no-progress &&
		ancestry_header &&
		test "$AH_K" = 8 &&
		# ... and a nonsensical value falls back to the default
		rm -f "$(ancestry_file)" &&
		git -c commitGraph.ancestryCheckpointSpacing=0 \
			commit-graph write --reachable --ancestry --no-progress &&
		ancestry_header &&
		test "$AH_K" = 2048
	)
'

test_expect_success 'checkpoint spacing above the cap counts as the cap' '
	git init spacingcap &&
	(
		cd spacingcap &&
		git config commitGraph.ancestryCheckpointSpacing 1000000000 &&
		dag_linear sc 4 &&
		ancestry_write &&
		test "$(ancestry_layer_field 8 4)" = 65536
	)
'

test_done
