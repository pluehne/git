#!/bin/sh

test_description='commit-graph ancestry store: builder, format, verify, split'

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

test_expect_success 'sibling commits sharing a committer date verify correctly' '
	git init sharedate &&
	(
		cd sharedate &&
		# two children of one root with the SAME committer date: generations
		# tie on date but stay strictly monotone (parent < child), and count[]
		# must still be correct (cross-checked by verify).
		test_commit --date "@1000 +0000" cd-root &&
		git checkout -q -b side &&
		test_commit --date "@2000 +0000" cd-b &&
		git checkout -q -B main cd-root &&
		test_commit --date "@2000 +0000" cd-a &&
		GIT_COMMITTER_DATE="@3000 +0000" git merge -q -m cd-m side &&
		ancestry_write &&
		git commit-graph verify --ancestry
	)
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
		ancestry_exists &&
		git commit-graph verify --ancestry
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
		! ancestry_exists &&
		ancestry_verify_fails "requires corrected commit dates"
	)
'

test_expect_success 'verify checks the store below a layer without corrected dates' '
	git init genmixed &&
	(
		cd genmixed &&
		test_commit m1 &&
		test_commit m2 &&
		git commit-graph write --reachable --split --ancestry --no-progress &&
		test_commit m3 &&
		git -c commitGraph.generationVersion=1 commit-graph write \
			--reachable --split=no-merge --no-progress &&
		test_line_count = 2 $graphdir/commit-graph-chain &&
		git commit-graph verify --ancestry 2>err &&
		test_grep "covers 2 of 3 commits" err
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

# --- format & staleness: corruption --------------------------------------------

test_expect_success 'setup repository for corruption tests' '
	git init corrupt &&
	(
		cd corrupt &&
		test_commit d1 &&
		test_commit d2 &&
		test_commit d3 &&
		test_commit d4 &&
		ancestry_write
	)
'

corrupt_ancestry_setup () {
	store=$(ancestry_file corrupt/.git) &&
	test_when_finished "rm -f $store && mv ancestry-backup $store" &&
	cp "$store" ancestry-backup &&
	chmod u+w "$store"
}

# ancestry_rejected <message> <reason>
#
# verify declines the store when it opens it, with <reason> in trace2,
# and reports <message>.
ancestry_rejected () {
	(
		cd corrupt &&
		rm -f verify.tr &&
		GIT_TRACE2_EVENT="$PWD/verify.tr" &&
		export GIT_TRACE2_EVENT &&
		ancestry_verify_fails "$1" &&
		test_grep "\"key\":\"open-failed\",\"value\":\"$2\"" \
			verify.tr
	)
}

# corrupt_ancestry_and_verify <offset> <hexbytes> <message> <reason>
corrupt_ancestry_and_verify () {
	corrupt_ancestry_setup &&
	ancestry_mutate "$1" "$2" corrupt/.git &&
	ancestry_rejected "$3" "$4"
}

ANCESTRY_BYTE_VERSION=4
ANCESTRY_BYTE_HASH=5
ANCESTRY_BYTE_CHUNK_COUNT=6
ANCESTRY_BYTE_RESERVED=7

test_expect_success PERL_TEST_HELPERS 'reject a bad signature' '
	corrupt_ancestry_and_verify 0 deadbeef "bad signature" signature
'

test_expect_success PERL_TEST_HELPERS 'reject a bad version' '
	corrupt_ancestry_and_verify $ANCESTRY_BYTE_VERSION ff "unsupported version" \
		version
'

test_expect_success PERL_TEST_HELPERS 'reject a bad hash version' '
	corrupt_ancestry_and_verify $ANCESTRY_BYTE_HASH ee \
		"different hash algorithm" hash-version
'

test_expect_success PERL_TEST_HELPERS 'reject a bad chunk count' '
	corrupt_ancestry_and_verify $ANCESTRY_BYTE_CHUNK_COUNT 80 \
		"malformed chunk table" chunk-lookup
'

test_expect_success PERL_TEST_HELPERS 'reject a non-zero reserved byte' '
	corrupt_ancestry_and_verify $ANCESTRY_BYTE_RESERVED 01 \
		"non-zero reserved byte" reserved
'

test_expect_success PERL_TEST_HELPERS 'reject a bad number of commits' '
	corrupt_ancestry_and_verify $(( $(ancestry_chunk_offset LAYR corrupt/.git) +
		$(test_oid rawsz) )) ffffffff \
		"invalid field widths" widths
'

test_expect_success PERL_TEST_HELPERS 'reject a stale graph oid' '
	corrupt_ancestry_and_verify $(ancestry_chunk_offset LAYR corrupt/.git) \
		$(test_oid zero) \
		"different commit-graph layer" stale
'

test_expect_success 'reject a store truncated within the header' '
	corrupt_ancestry_setup &&
	ancestry_truncate 6 corrupt/.git &&
	ancestry_rejected "is truncated" too-small
'

test_expect_success 'reject a store truncated within a chunk' '
	corrupt_ancestry_setup &&
	ancestry_truncate $(( $(ancestry_chunk_offset CNTS corrupt/.git) + 2 )) \
		corrupt/.git &&
	ancestry_rejected "malformed chunk table" chunk-lookup
'

test_expect_success 'reject a store one byte too short' '
	corrupt_ancestry_setup &&
	ancestry_truncate $(( $(wc -c <"$store") - 1 )) corrupt/.git &&
	ancestry_rejected "malformed chunk table" chunk-lookup
'

test_expect_success 'reject a store one byte too long' '
	corrupt_ancestry_setup &&
	printf "\000" >>"$store" &&
	ancestry_rejected "malformed chunk table" chunk-lookup
'

test_expect_success 'reject a store of another repository' '
	corrupt_ancestry_setup &&
	git init other &&
	(
		cd other &&
		test_commit x1 &&
		test_commit x2 &&
		ancestry_write
	) &&
	cp "$(ancestry_file other/.git)" "$store" &&
	ancestry_rejected "different commit-graph layer" stale
'

test_expect_success 'reject a layer without commits' '
	corrupt_ancestry_and_verify $(( $(ancestry_chunk_offset LAYR corrupt/.git) +
		$(test_oid rawsz) )) 00000000 "malformed layer chunk" layer
'

test_expect_success PERL_TEST_HELPERS 'reject a store that builds on a store below it' '
	corrupt_ancestry_setup &&
	ancestry_shift_base 1 corrupt/.git &&
	ancestry_rejected "builds on a store below it" base
'

for chunk in LAYR WALK CHAN CNTS CPOS
do
	test_expect_success PERL_TEST_HELPERS "reject a store with an empty $chunk chunk" '
		corrupt_ancestry_setup &&
		corrupt_chunk_file "$store" $chunk clear &&
		if test $chunk = LAYR
		then
			ancestry_rejected "malformed layer chunk" layer
		else
			ancestry_rejected "chunk of the wrong size" chunk-size
		fi
	'
done

test_expect_success PERL_TEST_HELPERS 'reject a store with an empty JUMP chunk' '
	corrupt_ancestry_setup &&
	corrupt_chunk_file "$store" JUMP clear &&
	ancestry_fixup_checksum corrupt/.git &&
	ancestry_rejected "does not end its walk at a path end" path-end
'

test_expect_success PERL_TEST_HELPERS 'verify detects a bad checksum' '
	corrupt_ancestry_setup &&
	corrupt_chunk_file "$store" CNTS 0 ff &&
	(
		cd corrupt &&
		ancestry_verify_fails "incorrect checksum"
	)
'

# --- store structure: chains, checkpoints, merge-deltas -----------------------
#
# A full --ancestry build writes the ancestry store. Its CHAIN table
# records, per commit position, the ID of its chain (dense, in the order the
# chains were started) and its 1-based position on that chain.
#
# verify --ancestry checks the store's checksum and that the chains form a
# contiguous ancestry partition.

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
		ancestry_exists &&
		git commit-graph verify --ancestry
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
		git commit-graph verify --ancestry &&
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
		test "$2" = 1 &&
		# a valid store passes chain consistency in verify.
		git commit-graph verify --ancestry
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
		test "$2" -gt 1 &&
		git commit-graph verify --ancestry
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

test_expect_success PERL_TEST_HELPERS 'verify rejects a broken chain link' '
	git init chain-link &&
	(
		cd chain-link &&
		test_commit u1 &&
		test_commit u2 &&
		test_commit u3 &&
		ancestry_write &&
		git commit-graph verify --ancestry &&
		ancestry_widths &&
		# Corrupt the chain ID of position 1 to an out-of-range value; the
		# structural check must reject it (checksum refixed first so control
		# reaches the structural stage).
		w=$(ancestry_walk_index 1) &&
		set -- $(ancestry_chain_get "$w") &&
		ancestry_chain_set "$w" $(( (1 << (A_CB - A_CPB - 3)) - 1 )) "$2" "$3" &&
		ancestry_fixup_checksum &&
		ancestry_verify_fails "is not a contiguous partition"
	)
'

test_expect_success PERL_TEST_HELPERS 'verify rejects a chain-position break' '
	git init chain-position &&
	(
		cd chain-position &&
		test_commit v1 &&
		test_commit v2 &&
		test_commit v3 &&
		git branch -M main &&
		git checkout -b vside v1 &&
		test_commit vs1 &&
		git checkout main &&
		git merge --no-ff -m merge vside &&
		ancestry_write &&
		git commit-graph verify --ancestry &&
		total=$(git rev-list --count --all) &&
		# Break the chain position of a commit, keeping its chain and
		# walk flags.
		w=$(ancestry_walk_index $(( total - 1 ))) &&
		set -- $(ancestry_chain_get "$w") &&
		ancestry_chain_set "$w" "$1" 0 "$3" &&
		ancestry_fixup_checksum &&
		ancestry_verify_fails "chain positions mismatch"
	)
'

test_expect_success PERL_TEST_HELPERS 'verify rejects walk flags that disagree with the parents' '
	git init walkflags &&
	(
		cd walkflags &&
		dag_linear wf 4 &&
		dag_commit refs/wf/side refs/wf/c1 &&
		git checkout -q refs/wf/tip &&
		ancestry_write &&

		# a path end whose walk continues instead of ending; the walk
		# visits the side branch first
		w=$(ancestry_walk_index $(ancestry_graph_pos refs/wf/side)) &&
		test "$w" = 0 &&
		set -- $(ancestry_chain_get "$w") &&
		test $(( $3 & 4 )) = 4 &&
		ancestry_chain_set "$w" "$1" "$2" $(( $3 & 3 )) &&
		ancestry_fixup_checksum &&
		ancestry_verify_fails "walk does not reach a parent" &&

		# the last walk entry, the root, would run past the store;
		# readers decline it
		rm -f "$(ancestry_file)" &&
		ancestry_write &&
		w=$(ancestry_walk_index $(ancestry_graph_pos refs/wf/root)) &&
		set -- $(ancestry_chain_get "$w") &&
		ancestry_chain_set "$w" "$1" "$2" $(( $3 & 3 )) &&
		ancestry_fixup_checksum &&
		ancestry_verify_fails "does not end its walk at a path end" &&

		# a merge-delta flag on a single-parent commit
		rm -f "$(ancestry_file)" &&
		ancestry_write &&
		w=$(ancestry_walk_index $(ancestry_graph_pos refs/wf/tip)) &&
		set -- $(ancestry_chain_get "$w") &&
		ancestry_chain_set "$w" "$1" "$2" $(( $3 | 2 )) &&
		ancestry_fixup_checksum &&
		ancestry_verify_fails "merge-delta for a non-merge"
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
		test "$AH_NUM_MERGE_DELTAS" = 2 &&
		git commit-graph verify --ancestry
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
		ancestry_exists &&
		git commit-graph verify --ancestry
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
		test "$AH_NUM_MERGE_DELTAS" = 0 &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 git commit-graph verify --ancestry
	)
'

test_expect_success PERL_TEST_HELPERS 'verify rejects a corrupt merge-delta payload' '
	git init merge-delta-payload &&
	(
		cd merge-delta-payload &&
		test_commit x1 &&
		test_commit x2 &&
		git branch -M main &&
		git checkout -b xside x1 &&
		test_commit xs1 &&
		git checkout -b xside2 x1 &&
		test_commit xs2 &&
		git checkout main &&
		git merge --no-ff -m merge xside xside2 &&
		ancestry_write &&
		git commit-graph verify --ancestry &&
		ancestry_header &&
		# Set the continuation bit on the last merge-delta byte, so its
		# varint runs past the payload, then refix the checksum so the
		# structural check -- not the checksum -- is what rejects the
		# store.
		test "$AH_NUM_MERGE_DELTAS" -ge 1 &&
		corrupt_chunk_file "$(ancestry_file)" MDLD \
			$(( $(ancestry_chunk_size MDLD) - 1 )) ff &&
		ancestry_fixup_checksum &&
		ancestry_verify_fails "merge-delta malformed"
	)
'

test_expect_success 'every commit reconstructs to its exact ancestor count' '
	git init reconstruct &&
	(
		cd reconstruct &&
		test_commit p1 &&
		test_commit p2 &&
		git branch -M main &&
		# a few interleaved branches and merges at different depths
		git checkout -b b1 p1 &&
		test_commit c1 &&
		git checkout main &&
		git merge --no-ff -m m1 b1 &&
		test_commit p3 &&
		git checkout -b b2 p2 &&
		test_commit c2 &&
		git checkout main &&
		git merge --no-ff -m m2 b2 &&
		test_commit p4 &&
		# small spacing forces deep first-parent replay during reconstruction
		git config commitGraph.ancestryCheckpointSpacing 1 &&
		ancestry_write &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 git commit-graph verify --ancestry
	)
'

test_expect_success PERL_TEST_HELPERS 'reconstruction finds a chain predecessor that is no ancestor' '
	git init chainorder &&
	(
		cd chainorder &&
		test_commit o1 &&
		test_commit o2 &&
		test_commit o3 &&
		git branch -M main &&
		git checkout -b oside o1 &&
		test_commit os1 &&
		git checkout main &&
		ancestry_write &&
		# Swap the chain coordinates of o2 and os1, in CHAN and in
		# CPOS alike, so that o3 follows os1 on its chain.
		ancestry_widths &&
		a=$(ancestry_graph_pos o2) &&
		b=$(ancestry_graph_pos os1) &&
		wa=$(ancestry_walk_index $a) &&
		wb=$(ancestry_walk_index $b) &&
		set -- $(ancestry_chain_get $wa) &&
		ca=$1 pa=$2 fa=$3 &&
		set -- $(ancestry_chain_get $wb) &&
		ancestry_chain_set $wa $1 $2 $fa &&
		ancestry_chain_set $wb $ca $pa $3 &&
		for i in $(test_seq 0 3)
		do
			case $(ancestry_bits_get CPOS $i $A_PB) in
			$a) sa=$i ;;
			$b) sb=$i ;;
			esac || return 1
		done &&
		ancestry_bits_set CPOS $sa $A_PB $b &&
		ancestry_bits_set CPOS $sb $A_PB $a &&
		ancestry_fixup_checksum &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=0 \
			git commit-graph verify --ancestry &&
		test_must_fail env GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 \
			git commit-graph verify --ancestry 2>err &&
		test_grep "chain predecessor is not an ancestor" err
	)
'

test_expect_success PERL_TEST_HELPERS 'reconstruction finds a wrong merge-delta value' '
	git init reconstruct-bad &&
	(
		cd reconstruct-bad &&
		test_commit r1 &&
		test_commit r2 &&
		git branch -M main &&
		git checkout -b rside r1 &&
		test_commit rs1 &&
		git checkout -b rside2 r1 &&
		test_commit rs2 &&
		git checkout main &&
		git merge --no-ff -m merge rside rside2 &&
		ancestry_write &&
		# The merge-delta raises one chain to position 1; raise it to 2.
		# The payload stays well-formed, but the merge'"'"'s vector now sums
		# to more than its ancestor count.
		test "$(ancestry_chunk_size MDLD)" = 2 &&
		ancestry_corrupt MDLD 1 02 &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=0 \
			git commit-graph verify --ancestry &&
		test_must_fail env GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 \
			git commit-graph verify --ancestry 2>err &&
		test_grep "reconstruct sum mismatch" err
	)
'

test_expect_success PERL_TEST_HELPERS 'verify finds merge-delta keys moved to other chains' '
	git init relabel &&
	(
		cd relabel &&
		test_commit l1 &&
		test_commit l2 &&
		git branch -M main &&
		git checkout -b lside l1 &&
		test_commit ls1 &&
		git checkout -b lside2 l1 &&
		test_commit ls2 &&
		git checkout -b lother l1 &&
		test_commit lo1 &&
		git checkout main &&
		git merge --no-ff -m merge lside lside2 &&
		ancestry_write &&
		test "$(ancestry_chunk_size MDLD)" = 2 &&
		cp "$(ancestry_file)" store.orig &&

		# a key past the chains is malformed
		ancestry_corrupt MDLD 0 7f &&
		test_must_fail git commit-graph verify --ancestry 2>err &&
		test_grep "merge-delta malformed" err &&

		# moving the raise to a chain the merge does not reach keeps
		# every sum, so only the deep check finds it
		cp store.orig "$(ancestry_file)" &&
		set -- $(ancestry_chain_entry $(ancestry_graph_pos lo1)) &&
		test "$2" = 1 &&
		ancestry_corrupt MDLD 0 $(printf "%02x" $1) &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=0 \
			git commit-graph verify --ancestry &&
		test_must_fail env GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 \
			git commit-graph verify --ancestry 2>err &&
		test_grep "vector disagrees with the parents" err
	)
'

test_expect_success PERL_TEST_HELPERS 'verify rejects an unsorted checkpoint index' '
	git init idxsort &&
	(
		cd idxsort &&
		git config commitGraph.ancestryCheckpointSpacing 4 &&
		dag_linear ix 24 &&
		ancestry_write &&
		ancestry_header &&
		test "$AH_NDELTA" -ge 2 &&
		ancestry_corrupt DCKI 8 00000000 &&
		ancestry_verify_fails "checkpoint index invalid"
	)
'

test_expect_success PERL_TEST_HELPERS 'verify rejects an unsorted merge-delta index' '
	setup_merge_deltas mdsort &&
	(
		cd mdsort &&
		ancestry_header &&
		test "$AH_NUM_MERGE_DELTAS" = 2 &&
		ancestry_corrupt MDLI 8 00000000 &&
		ancestry_verify_fails "merge-delta index invalid at entry 1"
	)
'

test_expect_success PERL_TEST_HELPERS 'verify reports, not crashes, on a malformed delta checkpoint' '
	git init deltamalformed &&
	(
		cd deltamalformed &&
		git config commitGraph.ancestryCheckpointSpacing 4 &&
		dag_linear dm 12 &&
		ancestry_write &&
		ancestry_header &&
		test "$AH_NDELTA" -ge 1 &&
		# a huge changed-entry count in the first DELTA record that the
		# payload cannot hold; the checksum is refixed so verify reaches
		# the structural stage instead of stopping at the checksum
		ancestry_corrupt DCKD 0 fffffff0 &&
		ancestry_verify_fails "delta checkpoint vector malformed"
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
		ancestry_exists &&
		git commit-graph verify --ancestry
	)
'

test_expect_success 'a no-op --ancestry rebuild of a fresh ancestry store does not rewrite it' '
	git init splitfresh &&
	(
		cd splitfresh &&
		test_commit sf1 &&
		test_commit sf2 &&
		git commit-graph write --reachable --ancestry --no-progress &&
		cp "$(ancestry_file)" ancestry-file.before &&
		# Backdate the ancestry store so a rewrite would be detectable by BOTH a
		# content compare and an mtime change (guards against a rewrite that
		# happens to reproduce identical bytes or preserve mtime).
		test_set_magic_mtime "$(ancestry_file)" &&
		# nothing changed: a second --ancestry write must be a no-op on the file
		git commit-graph write --reachable --ancestry --no-progress &&
		test_is_magic_mtime "$(ancestry_file)" &&
		test_cmp ancestry-file.before "$(ancestry_file)"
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

test_expect_success '--changed-paths --ancestry builds and verifies' '
	git init cprepo &&
	(
		cd cprepo &&
		test_commit cp1 &&
		test_commit cp2 &&
		git commit-graph write --reachable --changed-paths --ancestry --no-progress &&
		ancestry_exists &&
		git commit-graph verify --ancestry
	)
'

# --- deep histories -----------------------------------------------------------

test_expect_success 'a deep history builds and verifies across checkpoints' '
	git init deepspine &&
	(
		cd deepspine &&
		test_commit_bulk --id=m 600 &&
		git branch -M main &&
		git branch side main~300 &&
		git checkout side &&
		test_commit_bulk --id=s 40 &&
		git checkout main &&
		git merge --no-ff -m merge side &&
		git -c commitGraph.ancestryCheckpointSpacing=64 \
			commit-graph write --reachable --ancestry --no-progress &&
		ancestry_exists &&
		ancestry_header &&
		test "$AH_NFULL" -gt 1 &&
		test "$AH_NDELTA" -gt 1 &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 git commit-graph verify --ancestry
	)
'

# --- staleness, healing, and expiry -------------------------------------------

test_expect_success 'a missing ancestry store is not "fresh": the next write rebuilds it' '
	git init missing-store &&
	(
		cd missing-store &&
		test_commit f1 &&
		test_commit f2 &&
		ancestry_write &&
		ancestry_exists &&
		rm -f "$(ancestry_file)" &&
		# Freshness probes whether a store opens, as readers do, so a
		# missing store is rebuilt (that state would otherwise never
		# self-heal). A wholly absent store is the normal pre-build
		# state, so it is deliberately NOT traced as a fallback -- the
		# rebuild itself is the signal.
		test_env GIT_TRACE2_EVENT="$PWD/w.json" ancestry_write &&
		ancestry_exists &&
		test_grep ! "\"key\":\"open-failed\"" w.json &&
		git commit-graph verify --ancestry
	)
'

test_expect_success 'a store without the positions chunk is rejected' '
	git init nopositions &&
	(
		cd nopositions &&
		test_commit p1 &&
		test_commit p2 &&
		git checkout -b side p1 &&
		test_commit s1 &&
		git checkout - &&
		ancestry_write &&
		entry=$(ancestry_toc_entry CPOS) &&
		test -n "$entry" &&
		# rename the chunk to an ID readers do not know
		ancestry_mutate "$entry" 58504f53 &&
		ancestry_fixup_checksum &&
		test -z "$(ancestry_toc_entry CPOS)" &&
		ancestry_verify_fails "chunk of the wrong size"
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
		test "$AH_K" = 2048 &&
		git commit-graph verify --ancestry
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

# --- alternates / fork-network source resolution ------------------------------

test_expect_success 'a write to another object directory keys the store to its graph' '
	git init od-shared &&
	(
		cd od-shared &&
		test_commit c1 &&
		test_commit c2
	) &&
	git init od-fork &&
	echo "$PWD/od-shared/.git/objects" >od-fork/.git/objects/info/alternates &&
	main_oid=$(git -C od-shared rev-parse HEAD) &&
	git -C od-fork update-ref refs/heads/main "$main_oid" &&
	(
		cd od-fork &&
		test_commit f1 &&
		# the fork has a graph of its own, which the repository reads
		# before the shared one
		git commit-graph write --reachable --no-progress &&
		git -C ../od-shared rev-parse HEAD >tips &&
		git commit-graph write --stdin-commits --ancestry --no-progress \
			--object-dir="$PWD/../od-shared/.git/objects" <tips
	) &&
	git -C od-shared commit-graph verify --ancestry
'

test_expect_success 'verify --object-dir checks parents in the graph it verifies' '
	git init od-net &&
	(
		cd od-net &&
		test_commit_bulk --id=n1 5 &&
		git commit-graph write --reachable --split=no-merge \
			--no-ancestry --no-progress &&
		test_commit_bulk --id=n2 3 &&
		git commit-graph write --reachable --split=no-merge \
			--no-ancestry --no-progress &&
		test_commit_bulk --id=n3 2 &&
		# This store spans the three graph layers.
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress &&
		test_line_count = 3 $graphdir/commit-graph-chain
	) &&
	git init od-own &&
	echo "$PWD/od-net/.git/objects" >od-own/.git/objects/info/alternates &&
	(
		cd od-own &&
		test_commit_bulk --id=o 7 &&
		# A graph of its own orders commits differently.
		git commit-graph write --reachable --no-progress &&
		git commit-graph verify --shallow --ancestry \
			--object-dir="$PWD/../od-net/.git/objects"
	)
'

test_done
