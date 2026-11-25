#!/bin/sh

test_description='commit-graph ancestry store: builder, format, verify, split, config'

. ./test-lib.sh
. "$TEST_DIRECTORY"/lib-chunk.sh
. "$TEST_DIRECTORY"/lib-ancestry.sh

# Take full control of when graphs (and the ancestry store) are written.
GIT_TEST_COMMIT_GRAPH=0
GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS=0
GIT_TEST_COMMIT_GRAPH_ANCESTRY=0
export GIT_TEST_COMMIT_GRAPH GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS
export GIT_TEST_COMMIT_GRAPH_ANCESTRY

graphdir=".git/objects/info/commit-graphs"

# --- config and the write switch ----------------------------------------------

# A small linear history whose HEAD is a graphed commit, so the ancestry store
# covers the default branch.
test_expect_success 'setup linear repo and write ancestry store' '
	# reads default to off; these tests exercise them
	git config --global commitGraph.readAncestry true &&
	git init &&
	test_commit c1 &&
	test_commit c2 &&
	test_commit c3 &&
	test_commit c4 &&
	ancestry_write &&
	ancestry_exists
'

test_expect_success 'config write builds ancestry store; verify --ancestry passes' '
	rm -f "$(ancestry_file)" &&
	git -c commitGraph.writeAncestry=true commit-graph write --reachable --no-progress &&
	ancestry_exists &&
	git commit-graph verify --ancestry 2>err &&
	test_must_be_empty err
'

test_expect_success '--no-ancestry overrides config' '
	test_when_finished ancestry_write &&
	rm -f "$(ancestry_file)" &&
	git -c commitGraph.writeAncestry=true \
		commit-graph write --reachable --no-ancestry --no-progress &&
	! ancestry_exists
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
		git commit-graph verify --ancestry &&
		rc_check 1 main &&
		rc_check 1 cd-a &&
		rc_check 1 cd-b
	)
'

test_expect_success 'read path performs no writes' '
	find .git -type f | sort >files.before &&
	cp "$(ancestry_file)" store.before &&
	rc_check 1 c4 &&
	find .git -type f | sort >files.after &&
	test_cmp files.before files.after &&
	test_cmp store.before "$(ancestry_file)"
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
		git commit-graph verify --ancestry &&
		rc_check 1 u3
	)
'

test_expect_success 'count stays correct with HEAD not in the graph' '
	git init nothead &&
	(
		cd nothead &&
		test_commit n1 &&
		test_commit n2 &&
		# graph only the first commit, detach HEAD at the ungraphed one
		git commit-graph write --reachable --no-progress --split=no-merge &&
		git checkout -q --detach n2 &&
		# append a fresh commit that is not in any graph layer
		test_commit n3 &&
		git checkout -q --detach n3 &&
		rm -f "$(ancestry_file)" &&
		# build only over the earlier graphed set: HEAD (n3) is ungraphed
		git rev-parse n1 n2 >in &&
		git commit-graph write --stdin-commits --ancestry --no-progress <in &&
		ancestry_exists &&
		git commit-graph verify --ancestry &&
		rc_check 1 n2
	)
'

test_expect_success 'count stays correct with HEAD at an annotated tag' '
	git init taghead &&
	(
		cd taghead &&
		test_commit t1 &&
		test_commit t2 &&
		test_commit t3 &&
		git tag -a -m annotated atag &&
		# point HEAD directly at the annotated tag object (unpeeled)
		git symbolic-ref HEAD refs/tags/atag &&
		rm -f "$(ancestry_file)" &&
		ancestry_write 2>err &&
		ancestry_exists &&
		git commit-graph verify --ancestry &&
		rc_check 1 t3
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

# --- read-path corner cases ---------------------------------------------------

test_expect_success PERL_TEST_HELPERS,TIME_IS_64BIT,TIME_T_IS_64BIT \
	'overflow generations serve; a corrupt GDO2 reference falls back' '
	git init gdo2 &&
	(
		cd gdo2 &&
		# a far-future root pushes every descendant into the GDO2
		# overflow representation while keeping generations monotonic
		overflow_epoch=$((1 << 32)) &&
		test_commit --date "@$overflow_epoch +0000" ofbase &&
		git branch side &&
		test_commit --date "2005-01-01 00:00:00 +0000" left &&
		git checkout -q side &&
		test_commit --date "2005-01-02 00:00:00 +0000" right &&
		git commit-graph write --reachable --ancestry --no-progress &&
		git commit-graph verify --ancestry &&
		# positive: a VALID overflow chunk must not be over-rejected
		ancestry_two_modes --kind=merge_base merge-base --all left right &&
		# negative: point the merge base at an absurd overflow slot; the
		# store must not serve, and nothing may die by a signal
		corrupt_chunk_file .git/objects/info/commit-graph GDA2 \
			$(( $(ancestry_graph_pos ofbase) * 4 )) ffffffff &&
		test_might_fail env GIT_TRACE2_EVENT="$PWD/of.tr" \
			git merge-base --all left right &&
		test "$(ancestry_stat of.tr merge_base)" = 0
	)
'

test_expect_success 'merge bases come newest by committer date first' '
	git init mb-order &&
	(
		cd mb-order &&
		test_commit --date "2005-01-01 00:00:00 +0000" root &&
		git checkout -q -b deep &&
		test_commit --date "2005-03-01 00:00:00 +0000" d1 &&
		# a skewed clock: d2 is dated before its parent, so its
		# generation (corrected date) exceeds that of s1, which has
		# the newer committer date
		test_commit --date "2005-01-02 00:00:00 +0000" d2 &&
		git checkout -q -b shallow root &&
		test_commit --date "2005-02-01 00:00:00 +0000" s1 &&
		git checkout -q -b left &&
		git merge -q --no-ff -m left deep &&
		git checkout -q -b right deep &&
		git merge -q --no-ff -m right shallow &&
		git commit-graph write --reachable --ancestry --no-progress &&
		ancestry_two_modes --kind=merge_base merge-base --all left right &&
		git rev-parse s1 d2 >expect &&
		test_cmp expect two-modes.actual &&
		git merge-base left right >actual &&
		git rev-parse s1 >expect &&
		test_cmp expect actual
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
# The reader declines the store when it opens it, with <reason> in trace2,
# and verify reports <message>.
ancestry_rejected () {
	(
		cd corrupt &&
		rc_check 0 d4 &&
		test_grep "\"key\":\"open-failed\",\"value\":\"$2\"" \
			two-modes.tr &&
		ancestry_verify_fails "$1"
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

test_expect_success 'setup a chain of three stores' '
	git init chain3 &&
	(
		cd chain3 &&
		for i in 1 2 3
		do
			test_commit l$i &&
			ancestry_write --split=no-merge || return 1
		done &&
		test_line_count = 3 .git/objects/info/commit-graphs/commit-graph-chain
	)
'

# chain_rejected <message> <reason>
#
# The reader declines the chain in "fault" with <reason> in trace2 and
# answers as the walk does (possibly from the layers below), and verify
# reports <message>.
chain_rejected () {
	(
		cd fault &&
		git -c commitGraph.readAncestry=false rev-list --count l3 >expect &&
		GIT_TRACE2_EVENT="$PWD/chain.tr" git rev-list --count l3 >actual &&
		test_cmp expect actual &&
		test_grep "\"key\":\"open-failed\",\"value\":\"$2\"" \
			chain.tr &&
		ancestry_verify_fails "$1"
	)
}

# with_middle_as_tip <command>...
#
# Run <command> in "fault" while its chain ends at the middle layer, so that
# the helpers for the tip store change the middle one.
with_middle_as_tip () {
	(
		cd fault &&
		chain=.git/objects/info/commit-graphs/commit-graph-chain &&
		mv $chain chain.bak &&
		head -n 2 chain.bak >$chain &&
		"$@" &&
		mv -f chain.bak $chain
	)
}

test_expect_success 'reject a chain whose bottom store is missing' '
	rm -rf fault && cp -R chain3 fault &&
	rm fault/.git/objects/info/commit-graphs/graph-$(head -n 1 \
		fault/.git/objects/info/commit-graphs/commit-graph-chain).ancestry &&
	chain_rejected "missing for a lower commit-graph layer" missing-base
'

test_expect_success PERL_TEST_HELPERS 'reject a store built on another store below it' '
	rm -rf fault && cp -R chain3 fault &&
	(
		cd fault &&
		ancestry_corrupt ABAS $(( $(test_oid rawsz) + 3 )) ff
	) &&
	chain_rejected "built on a different store below it" cover-key
'

test_expect_success 'reject a chain with a gap between two stores' '
	rm -rf fault && cp -R chain3 fault &&
	with_middle_as_tip ancestry_shift_base 1 &&
	chain_rejected "overlap or leave a gap" partition
'

test_expect_success 'reject a chain that does not reach its top' '
	rm -rf fault && cp -R chain3 fault &&
	(
		cd fault &&
		ancestry_shift_base 1
	) &&
	chain_rejected "does not cover the whole commit-graph" total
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

test_expect_success PERL_TEST_HELPERS 'an empty CCRE chunk declines' '
	corrupt_ancestry_setup &&
	corrupt_chunk_file "$store" CCRE clear &&
	ancestry_fixup_checksum corrupt/.git &&
	(
		cd corrupt &&
		rc_check 0 d4 &&
		ancestry_verify_fails "ancestor count out of range"
	)
'

test_expect_success PERL_TEST_HELPERS 'verify detects a bad checksum' '
	corrupt_ancestry_setup &&
	corrupt_chunk_file "$store" CNTS 0 ff &&
	(
		cd corrupt &&
		ancestry_verify_fails "incorrect checksum"
	)
'

test_expect_success PERL_TEST_HELPERS 'a count out of range is declined' '
	corrupt_ancestry_setup &&
	(
		cd corrupt &&
		# all ones: more ancestors than d1 has commits above it
		ancestry_corrupt CNTS 0 ff &&
		rc_check 0 d1 &&
		ancestry_two_modes --walk --kind=ahead_behind for-each-ref \
			--format="%(ahead-behind:d4)" refs/tags/d1 &&
		ancestry_verify_fails "ancestor count out of range"
	)
'

test_expect_success PERL_TEST_HELPERS 'a merge-base candidate count out of range is declined' '
	git init mbcount &&
	(
		cd mbcount &&
		git config commitGraph.readAncestry true &&
		test_commit r &&
		git checkout -q -b side &&
		test_commit s1 &&
		git checkout -q -b main r &&
		test_commit m1 &&
		git merge -q --no-ff -m x side &&
		git checkout -q -b other &&
		test_commit b1 &&
		git checkout -q main &&
		test_commit a1 &&
		git commit-graph write --reachable --ancestry --no-progress &&
		# all ones for the counts of s1 and m1, the only commits with two
		ancestry_widths &&
		n=$(git rev-list --all | wc -l) &&
		slot=0 &&
		while test $slot -lt $n
		do
			if test "$(ancestry_bits_get CNTS $slot "$A_PB")" = 2
			then
				ancestry_bits_set CNTS $slot "$A_PB" \
					$(((1 << A_PB) - 1)) || return 1
			fi &&
			slot=$((slot + 1)) || return 1
		done &&
		ancestry_fixup_checksum &&
		ancestry_two_modes --walk --kind=merge_base merge-base --all main other
	)
'

test_expect_success PERL_TEST_HELPERS 'verify --shallow checks only the tip layer' '
	git init shallowverify &&
	(
		cd shallowverify &&
		test_commit sv1 &&
		test_commit sv2 &&
		git commit-graph write --reachable --split=no-merge --ancestry &&
		test_commit sv3 &&
		git commit-graph write --reachable --split=no-merge --ancestry &&
		base=$(head -n 1 $graphdir/commit-graph-chain) &&
		corrupt_chunk_file $graphdir/graph-$base.ancestry CNTS 0 ff &&
		ancestry_verify_fails "incorrect checksum" &&
		git commit-graph verify --ancestry --shallow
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

test_expect_success 'an append keeps the chain of HEAD for HEAD' '
	git init chain-head &&
	(
		cd chain-head &&
		test_commit h1 &&
		git branch -M main &&
		ancestry_write --split=no-merge &&
		git checkout -b side &&
		test_commit h2 &&
		git checkout main &&
		ancestry_write --split=no-merge &&
		test_commit h3 &&
		ancestry_write --split=no-merge &&
		# h2 arrives first, on a branch that HEAD does not reach, so
		# the chain that h1 started is left for h3, the only commit of
		# the top layer.
		set -- $(ancestry_chain_get 0) &&
		test "$1 $2" = "0 2"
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
		rc_check 0 refs/wf/tip &&
		test_grep "\"key\":\"open-failed\",\"value\":\"path-end\"" \
			two-modes.tr &&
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

test_expect_success PERL_TEST_HELPERS 'a checkpoint flag without a checkpoint is declined' '
	git init flagnorecord &&
	(
		cd flagnorecord &&
		dag_linear fn 4 &&
		git checkout -q refs/fn/tip &&
		ancestry_write &&
		# no checkpoints at the default spacing: flag the tip as one
		w=$(ancestry_walk_index $(ancestry_graph_pos refs/fn/tip)) &&
		set -- $(ancestry_chain_get "$w") &&
		ancestry_chain_set "$w" "$1" "$2" $(( $3 | 1 )) &&
		ancestry_fixup_checksum &&
		ancestry_two_modes --walk --kind=ahead_behind for-each-ref \
			--format="%(ahead-behind:refs/fn/root)" refs/fn/tip &&
		test_trace2_data ancestry ahead-behind reconstruct <two-modes.tr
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

# wide_merges <prefix> <count> <group> <time>  -> a fast-import stream of
# <count> commits off main, each on its own branch, merged into main <group>
# at a time
wide_merges () {
	awk -v p="$1" -v n="$2" -v g="$3" -v t="$4" 'BEGIN {
		for (i = 1; i <= n; i++)
			printf "commit refs/heads/%s%d\nmark :%d\ncommitter C <c@example.com> %d +0000\ndata 1\nb\nfrom refs/heads/main^0\n", p, i, i, t + i
		for (k = 0; k < n; k += g) {
			printf "commit refs/heads/main\ncommitter C <c@example.com> %d +0000\ndata 1\nm\n", t + n + k
			if (!k)
				printf "from refs/heads/main^0\n"
			for (j = k + 1; j <= k + g && j <= n; j++)
				printf "merge :%d\n", j
		}
	}'
}

# wide_line <branch> <count>  -> <count> commits on top of main, as <branch>
wide_line () {
	_tip=$(git rev-parse main) &&
	for _i in $(test_seq $2)
	do
		_tip=$(git commit-tree -p $_tip -m "$1 $_i" main^{tree}) || return 1
	done &&
	git update-ref refs/heads/$1 $_tip
}

test_expect_success 'wide base vectors are flattened in live layers and appends' '
	git init wide &&
	(
		cd wide &&
		git config commitGraph.ancestryCheckpointSpacing 8 &&
		test_commit_bulk 9 &&
		git branch -M main &&
		# Past the checkpoint at the ninth commit, the sixth merge holds
		# more than 2,048 chains above it.
		wide_merges b 2100 350 1200000000 | git fast-import --quiet &&
		wide_line tail 25 &&
		git commit-graph write --reachable --split --ancestry --no-progress &&
		# A live layer over the merge reconstructs its vector and
		# flattens it, ...
		live=$(git commit-tree -p main -m live main^{tree}) &&
		ancestry_two_modes --kind=count rev-list --count $live &&
		ancestry_live_fired two-modes.tr &&
		test_grep "\"key\":\"flattened-vectors\",\"value\":\"[1-9]" two-modes.tr &&
		# ... and so does an append.
		wide_merges c 8 4 1300000000 | git fast-import --quiet &&
		wide_line main 8 &&
		GIT_TRACE2_EVENT="$PWD/append.tr" git commit-graph write \
			--reachable --split=no-merge --ancestry --no-progress &&
		test_grep "\"key\":\"delta-build\"" append.tr &&
		test_grep "\"key\":\"flattened-vectors\",\"value\":\"[1-9]" append.tr &&
		test_line_count = 2 .git/objects/info/commit-graphs/commit-graph-chain &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 git commit-graph verify --ancestry &&
		assert_ab_equiv main refs/heads/ &&
		assert_lr_equiv b1 c1 &&
		ancestry_two_modes --kind=merge_base merge-base --all c1 b2100
	)
'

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
		git commit-graph verify --ancestry &&
		# A live layer over the budget declines, and main walks.
		git checkout -b twside2 tw1 &&
		test_commit tw4 &&
		git checkout -b twside2b tw1 &&
		test_commit tw5 &&
		git checkout main &&
		git merge -m merge2 twside2 twside2b &&
		test_env GIT_TEST_COMMIT_GRAPH_ANCESTRY_PAYLOAD_BUDGET=1 \
			ancestry_two_modes --kind=ahead_behind for-each-ref \
			--format="%(ahead-behind:tw1)" refs/heads/ &&
		test_grep "\"key\":\"live-fallback\",\"value\":\"too-wide\"" two-modes.tr &&
		# A process that needs two live layers tries to build one once.
		test_env GIT_TEST_COMMIT_GRAPH_ANCESTRY_PAYLOAD_BUDGET=1 \
			ancestry_two_modes --walk --kind=count rev-list --count \
			--left-right main...twside2 &&
		test "$(grep -c "\"key\":\"live-fallback\"" two-modes.tr)" = 1
	)
'

test_expect_success 'a live layer over a missing commit declines' '
	git init livemissing &&
	(
		cd livemissing &&
		git config maintenance.auto false &&
		test_commit lm1 &&
		test_commit lm2 &&
		ancestry_write &&
		test_commit lm3 &&
		test_commit lm4 &&
		rm -f .git/objects/$(test_oid_to_path $(git rev-parse lm3)) &&
		test_must_fail git -c commitGraph.readAncestry=false \
			rev-list --count HEAD &&
		test_must_fail env GIT_TRACE2_EVENT="$PWD/lm.tr" \
			git rev-list --count HEAD &&
		test_grep "\"key\":\"live-fallback\",\"value\":\"unreadable\"" lm.tr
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

test_expect_success PERL_TEST_HELPERS 'a corrupt checkpoint entry count falls back' '
	git init prealloc &&
	(
		cd prealloc &&
		git config commitGraph.ancestryCheckpointSpacing 4 &&
		dag_linear pa 8 &&
		ancestry_write &&
		# the entry count opens the first FULL checkpoint record
		corrupt_chunk_file "$(ancestry_file)" FCKD 0 7ffffff0 &&
		# reconstruction hits the corrupt record, rejects it, and the
		# pair falls back -- answers stay exact, nothing dies
		ancestry_two_modes for-each-ref \
			--format="%(refname) %(ahead-behind:refs/pa/root)" refs/pa &&
		test_trace2_data ancestry ahead-behind reconstruct <two-modes.tr
	)
'

test_expect_success PERL_TEST_HELPERS 'ancestor checks read a corrupt checkpoint record only up to their chain' '
	git init prechain &&
	(
		cd prechain &&
		test_commit base &&
		git branch -M main &&
		for b in s t
		do
			git checkout -q -b $b main &&
			test_commit ${b}1 &&
			test_commit ${b}2 &&
			git checkout -q main &&
			git merge -q --no-ff -m "merge $b" $b || return 1
		done &&
		git checkout -q s &&
		test_commit s3 &&
		git checkout -q main &&
		test_commit_bulk 4 &&
		git -c commitGraph.ancestryCheckpointSpacing=8 \
			commit-graph write --reachable --ancestry --no-progress &&
		# main stops at the only checkpoint, a FULL record of three
		# chains: main, s, and t; claim more entries than it holds
		test "$(ancestry_be $(ancestry_chunk_offset FCKD) 4)" = 3 &&
		ancestry_corrupt FCKD 0 7ffffff0 &&
		# s2 is on a chain before the end of the record
		ancestry_two_modes --kind=containment \
			merge-base --is-ancestor s2 main &&
		# t2 is on the last chain, s3 above what the record holds for
		# s: both need the whole record, and decline
		ancestry_two_modes --walk --kind=containment \
			merge-base --is-ancestor t2 main &&
		test_trace2_data ancestry containment reconstruct <two-modes.tr &&
		ancestry_two_modes --walk --kind=containment \
			merge-base --is-ancestor s3 main
	)
'

test_expect_success PERL_TEST_HELPERS 'a checkpoint record of no entries but a payload is declined' '
	git init emptyfull &&
	(
		cd emptyfull &&
		git config commitGraph.ancestryCheckpointSpacing 4 &&
		dag_commit refs/ef/m0 &&
		for i in 1 2 3 4 5 6 7 8
		do
			dag_commit refs/ef/s$i-1 refs/ef/m$((i - 1)) &&
			dag_commit refs/ef/s$i-2 refs/ef/s$i-1 &&
			dag_commit refs/ef/s$i refs/ef/s$i-2 &&
			dag_commit refs/ef/m$i refs/ef/m$((i - 1)) refs/ef/s$i ||
			return 1
		done &&
		ancestry_write &&
		for i in 1 2 3 4 5 6 7
		do
			for j in 2 3 4 5 6 7 8
			do
				test $i -lt $j || continue
				dag_commit refs/ef/new$i-$j refs/ef/s$i refs/ef/m$j ||
				return 1
			done || return 1
		done &&
		# zero the entry count of the first FULL checkpoint record, whose
		# payload stays; merge bases reconstruct through it, and so do
		# live merges their parents
		ancestry_corrupt FCKD 0 00000000 &&
		mb_each refs/ef/m8 "refs/ef/s*" &&
		test_grep "\"key\":\"merge-base\",\"value\":\"reconstruct\"" \
			mb-each.tr &&
		git for-each-ref --format="%(refname)" "refs/ef/new*" >new &&
		while read ref
		do
			git -c commitGraph.readAncestry=false \
				rev-list --count $ref >expect &&
			git rev-list --count $ref >actual &&
			test_cmp expect actual || return 1
		done <new &&
		ancestry_verify_fails "checkpoint"
	)
'

test_expect_success PERL_TEST_HELPERS 'a walk that loops through a merge-delta stops at its pair budget' '
	git init pairbudget &&
	(
		cd pairbudget &&
		git config commitGraph.ancestryCheckpointSpacing 1024 &&
		dag_commit refs/pb/m0 &&
		sides= &&
		for i in $(test_seq 1 20)
		do
			dag_commit refs/pb/s$i refs/pb/m0 &&
			sides="$sides refs/pb/s$i" || return 1
		done &&
		dag_commit refs/pb/merge refs/pb/m0 $sides &&
		dag_commit refs/pb/t1 refs/pb/merge &&
		for i in $(test_seq 2 20)
		do
			dag_commit refs/pb/t$i refs/pb/t$((i - 1)) || return 1
		done &&
		ancestry_write &&
		ancestry_header &&
		ancestry_widths &&

		# send the root back to the octopus, whose merge-delta of 20
		# pairs a walk then gathers once per two steps
		root=$(ancestry_walk_index $(ancestry_graph_pos refs/pb/m0)) &&
		merge=$(ancestry_walk_index $(ancestry_graph_pos refs/pb/merge)) &&
		nj=$(( $(ancestry_chunk_size JUMP) * 8 / (2 * A_PB) )) &&
		i=0 &&
		while test $i -lt $nj &&
		      test $(ancestry_bits_get JUMP $((2 * i)) $A_PB) != $root
		do
			i=$((i + 1)) || return 1
		done &&
		test $i -lt $nj &&
		chmod u+w "$(ancestry_file)" &&
		ancestry_bits_set JUMP $((2 * i + 1)) $A_PB $merge &&
		ancestry_fixup_checksum &&

		# the walk from s1 never finds t20; it declines once it holds
		# more pairs than a valid walk could, well before it has taken
		# as many steps as there are commits
		ancestry_two_modes --walk --kind=containment \
			merge-base --is-ancestor refs/pb/t20 refs/pb/s1 &&
		test $(ancestry_stat two-modes.tr reconstruct_steps) -lt $AH_NUM
	)
'

test_expect_success PERL_TEST_HELPERS 'a delta checkpoint that deltas against itself declines' '
	git init deltaloop &&
	(
		cd deltaloop &&
		git config commitGraph.ancestryCheckpointSpacing 2 &&
		dag_commit refs/dl/m0 &&
		dag_commit refs/dl/s1 refs/dl/m0 &&
		dag_commit refs/dl/m1 refs/dl/m0 refs/dl/s1 &&
		for i in $(test_seq 2 16)
		do
			dag_commit refs/dl/m$i refs/dl/m$((i - 1)) || return 1
		done &&
		ancestry_write &&
		test $(ancestry_chunk_size DCKI) -gt 0 &&
		# every delta hop leads back to the same record
		w=$(ancestry_be $(ancestry_chunk_offset DCKI) 4) &&
		ancestry_corrupt DCKD 4 $(printf "%08x" $w) &&
		# pairs that need the record decline, the others are served
		ancestry_two_modes --kind=ahead_behind for-each-ref \
			--format="%(refname) %(ahead-behind:refs/dl/s1)" "refs/dl/m*" &&
		test_grep "\"key\":\"ahead-behind\",\"value\":\"reconstruct\"" \
			two-modes.tr &&
		ancestry_verify_fails "delta checkpoint chain broken"
	)
'

for delta in -1 1
do
	test_expect_success PERL_TEST_HELPERS "a delta checkpoint count off by $delta declines" '
		rm -rf deltacount &&
		git init deltacount &&
		(
			cd deltacount &&
			git config commitGraph.ancestryCheckpointSpacing 2 &&
			dag_commit refs/dc/m0 &&
			for i in $(test_seq 1 8)
			do
				dag_commit refs/dc/s$i refs/dc/m$((i - 1)) &&
				dag_commit refs/dc/m$i refs/dc/m$((i - 1)) \
					refs/dc/s$i || return 1
			done &&
			ancestry_write &&
			# the first record raises entries, and its end stays
			n=$(ancestry_be $(ancestry_chunk_offset DCKD) 4) &&
			test $n -gt 0 &&
			ancestry_corrupt DCKD 0 $(printf "%08x" $((n + delta))) &&
			ancestry_two_modes --kind=ahead_behind for-each-ref \
				--format="%(refname) %(ahead-behind:refs/dc/m0)" \
				"refs/dc/*" &&
			test_grep "\"key\":\"ahead-behind\",\"value\":\"reconstruct\"" \
				two-modes.tr &&
			ancestry_verify_fails "delta checkpoint vector malformed"
		)
	'
done

test_expect_success PERL_TEST_HELPERS 'verify rejects an unsorted checkpoint index' '
	git init idxsort &&
	(
		cd idxsort &&
		git config commitGraph.ancestryCheckpointSpacing 4 &&
		dag_linear ix 24 &&
		ancestry_write &&
		ancestry_header &&
		test "$AH_NDELTA" -ge 2 &&
		# Readers do not check the order, but must stay in bounds.
		ancestry_corrupt DCKI 8 00000000 &&
		git for-each-ref \
			--format="%(refname) %(ahead-behind:refs/ix/root)" \
			refs/ix &&
		ancestry_verify_fails "checkpoint index invalid"
	)
'

test_expect_success PERL_TEST_HELPERS 'a chain run past the positions array falls back' '
	git init chainindexcorrupt &&
	(
		cd chainindexcorrupt &&
		dag_linear ci 8 &&
		ancestry_write &&
		# End the first created chain far past the positions array,
		# which resolving a merge-base candidate on it reads.
		ancestry_corrupt CCRE 0 7fffffff &&
		ancestry_two_modes --walk merge-base refs/ci/tip refs/ci/c3 &&
		test_trace2_data ancestry merge-base resolve <two-modes.tr &&
		ancestry_verify_fails "chain positions mismatch"
	)
'

test_expect_success PERL_TEST_HELPERS 'a wrong chain positions slot makes merge-base fall back' '
	git init chainposcorrupt &&
	(
		cd chainposcorrupt &&
		dag_linear cp 8 &&
		ancestry_write &&
		# The merge base c2 is the third commit of the only chain;
		# point its slot at c6, a descendant of both queried commits.
		ancestry_widths &&
		ancestry_bits_set CPOS 2 "$A_PB" $(ancestry_graph_pos refs/cp/c6) &&
		ancestry_fixup_checksum &&
		ancestry_two_modes --walk merge-base refs/cp/c4 refs/cp/c2 &&
		test_trace2_data ancestry merge-base resolve <two-modes.tr
	)
'

test_expect_success PERL_TEST_HELPERS 'a walk index out of range makes containment fall back' '
	git init walkcorrupt &&
	(
		cd walkcorrupt &&
		dag_linear wc 8 &&
		ancestry_write &&
		# c6 is not reachable from c3, but has no chain entry now.
		ancestry_widths &&
		ancestry_bits_set WALK $(ancestry_graph_pos refs/wc/c6) "$A_PB" \
			$(( (1 << A_PB) - 1 )) &&
		ancestry_fixup_checksum &&
		# a reachable tip after the failing one gets the answer of the walk
		git update-ref refs/wc/zz refs/wc/c1 &&
		git update-ref -d refs/wc/c1 &&
		ancestry_two_modes for-each-ref --merged=refs/wc/c3 refs/wc/ &&
		test_trace2_data ancestry containment reconstruct <two-modes.tr
	)
'

test_expect_success PERL_TEST_HELPERS 'a reachable tip the store cannot place takes the walk' '
	git init walkside &&
	(
		cd walkside &&
		dag_linear ws 4 &&
		dag_commit refs/ws/s1 refs/ws/c1 &&
		dag_commit refs/ws/m refs/ws/c3 refs/ws/s1 &&
		ancestry_write &&
		# m reaches s1 through its merge-delta, without the walk entry
		# of s1, which now points nowhere.
		ancestry_widths &&
		ancestry_bits_set WALK $(ancestry_graph_pos refs/ws/s1) "$A_PB" \
			$(( (1 << A_PB) - 1 )) &&
		ancestry_fixup_checksum &&
		ancestry_two_modes for-each-ref --merged=refs/ws/m refs/ws/ &&
		test_grep "refs/ws/s1" two-modes.actual &&
		test_trace2_data ancestry containment reconstruct <two-modes.tr
	)
'

# Two octopus merges, each with a merge-delta, below the checkpoint spacing.
test_expect_success PERL_TEST_HELPERS 'a merge-delta span outside its chunk falls back' '
	setup_merge_deltas mdspan &&
	(
		cd mdspan &&
		ancestry_header &&
		test "$AH_NUM_MERGE_DELTAS" = 2 &&
		# End the first payload past the chunk, which also makes the
		# second start after it ends.
		ancestry_corrupt MDLI 4 ffffffff &&
		ancestry_two_modes --walk for-each-ref \
			--format="%(refname) %(ahead-behind:refs/heads/main)" refs/heads &&
		test_trace2_data ancestry ahead-behind reconstruct <two-modes.tr &&
		ancestry_verify_fails "merge-delta index invalid at entry 0"
	)
'

test_expect_success PERL_TEST_HELPERS 'verify rejects an unsorted merge-delta index' '
	setup_merge_deltas mdsort &&
	(
		cd mdsort &&
		ancestry_header &&
		test "$AH_NUM_MERGE_DELTAS" = 2 &&
		# Readers do not check the order, but must stay in bounds.
		ancestry_corrupt MDLI 8 00000000 &&
		git for-each-ref \
			--format="%(refname) %(ahead-behind:refs/heads/main)" \
			refs/heads &&
		ancestry_verify_fails "merge-delta index invalid at entry 1"
	)
'

test_expect_success PERL_TEST_HELPERS 'a wrapping key gap is rejected, not folded' '
	git init ulebwrap &&
	(
		cd ulebwrap &&
		git config commitGraph.ancestryCheckpointSpacing 1 &&
		# a merge of four disjoint roots: its checkpoint vector is wide
		# enough to rewrite in place
		dag_commit refs/heads/side &&
		dag_commit refs/uw/r2 &&
		dag_commit refs/uw/r3 &&
		dag_commit refs/uw/r4 &&
		dag_commit refs/heads/main side refs/uw/r2 refs/uw/r3 refs/uw/r4 &&
		m=$(git rev-parse main) &&
		git checkout -q main &&
		ancestry_write &&
		ancestry_header &&
		mpos=$(ancestry_graph_pos "$m") &&
		w=$(ancestry_walk_index "$mpos") &&
		i=0 &&
		start=0 &&
		off= &&
		idx=$(ancestry_chunk_offset FCKI) &&
		while test "$i" -lt "$AH_NFULL"
		do
			end=$(ancestry_be $(( idx + 8 * i + 4 )) 4) &&
			if test "$(ancestry_be $(( idx + 8 * i )) 4)" = "$w"
			then
				off=$start &&
				len=$(( end - start )) &&
				break
			fi &&
			start=$end &&
			i=$(( i + 1 )) || exit 1
		done &&
		test -n "$off" &&
		test "$len" -ge 12 &&
		# Rewrite the record in place as a two-pair FULL vector, chain 3
		# and then a five-byte varint gap that wraps the second key to
		# chain 0. Folding it with another vector would write out of
		# bounds, so readers decline, and so do single ancestor checks
		# that do not find the ancestor before the wrap.
		corrupt_chunk_file "$(ancestry_file)" FCKD "$off" 00000002 &&
		ancestry_corrupt FCKD $(( off + 4 )) 03018efefefe7c01 &&
		ancestry_two_modes --walk --kind=containment for-each-ref \
			--merged=main --merged=refs/uw/r2 refs/heads &&
		for r in side refs/uw/r2 refs/uw/r3
		do
			ancestry_two_modes --walk --kind=merge_base \
				merge-base --all main $r &&
			ancestry_two_modes --walk --kind=containment \
				merge-base --is-ancestor $r main || exit 1
		done &&
		ancestry_verify_fails "checkpoint vector malformed"
	)
'

test_expect_success PERL_TEST_HELPERS 'a checkpoint record longer than its count is declined' '
	git init shortcount &&
	(
		cd shortcount &&
		git config commitGraph.ancestryCheckpointSpacing 1 &&
		dag_commit refs/heads/side &&
		dag_commit refs/sc/r2 &&
		dag_commit refs/heads/main side refs/sc/r2 &&
		ancestry_write &&
		ancestry_header &&
		w=$(ancestry_walk_index $(ancestry_graph_pos main)) &&
		i=0 &&
		start=0 &&
		off= &&
		idx=$(ancestry_chunk_offset FCKI) &&
		while test "$i" -lt "$AH_NFULL"
		do
			end=$(ancestry_be $(( idx + 8 * i + 4 )) 4) &&
			if test "$(ancestry_be $(( idx + 8 * i )) 4)" = "$w"
			then
				off=$start &&
				break
			fi &&
			start=$end &&
			i=$(( i + 1 )) || exit 1
		done &&
		test -n "$off" &&
		# one entry fewer than the record holds
		count=$(ancestry_be $(( $(ancestry_chunk_offset FCKD) + off )) 4) &&
		corrupt_chunk_file "$(ancestry_file)" FCKD "$off" \
			$(printf "%08x" $(( count - 1 ))) &&
		ancestry_fixup_checksum &&
		ancestry_two_modes --walk --kind=ahead_behind for-each-ref \
			--format="%(ahead-behind:side)" refs/heads/main &&
		ancestry_verify_fails "checkpoint vector malformed"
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

test_expect_success PERL_TEST_HELPERS 'a cyclic delta checkpoint falls back' '
	git init deltacycle &&
	(
		cd deltacycle &&
		git config commitGraph.ancestryCheckpointSpacing 4 &&
		dag_linear dc 12 &&
		ancestry_write &&
		ancestry_header &&
		test "$AH_NDELTA" -ge 1 &&
		# Make the first DELTA checkpoint its own predecessor.
		ancestry_corrupt DCKD 4 \
			"$(printf "%08x" "$(ancestry_be "$(ancestry_chunk_offset DCKI)" 4)")" &&
		ancestry_two_modes for-each-ref \
			--format="%(refname) %(ahead-behind:refs/dc/root)" refs/dc &&
		test_trace2_data ancestry ahead-behind reconstruct <two-modes.tr &&
		ancestry_two_modes --walk --kind=merge_base \
			merge-base --all refs/dc/tip refs/dc/root &&
		ancestry_verify_fails "delta checkpoint chain broken"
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

test_expect_success 'a top layer written without a store leaves the stores below serving' '
	(
		cd splitrepo &&
		test_commit s4 &&
		git commit-graph write --reachable --split=no-merge --no-ancestry \
			--no-progress &&
		test_line_count = 3 "$graphdir/commit-graph-chain" &&
		top=$(tail -n 1 "$graphdir/commit-graph-chain") &&
		test_path_is_missing "$graphdir/graph-$top.ancestry" &&
		# They serve the commits they cover and, without live layers,
		# decline the others.
		mb_check 1 s3 s2 &&
		ancestry_two_modes --walk --kind=merge_base \
			-c commitGraph.ancestryLiveLimit=0 merge-base --all s4 s3 &&
		test_trace2_data ancestry merge-base uncovered <two-modes.tr &&
		git commit-graph verify --ancestry 2>err &&
		test_grep "the ancestry store covers 3 of 4 commits" err
	) &&
	# Maintenance takes the top layer for stale and gives it a store.
	rm -rf splitmaint &&
	cp -R splitrepo splitmaint &&
	(
		cd splitmaint &&
		GIT_TRACE2_EVENT="$PWD/m.tr" git -c commitGraph.writeAncestry=true \
			-c maintenance.commit-graph.auto=1 \
			maintenance run --auto --task=commit-graph &&
		test_grep "\"git\",\"commit-graph\",\"write\"" m.tr &&
		git commit-graph verify --ancestry 2>err &&
		test_must_be_empty err &&
		mb_check 1 s4 s3 &&
		test "$(ancestry_stat two-modes.tr served_live)" = 0
	)
'

test_expect_success 'a new split layer without --ancestry is served from a live layer' '
	(
		cd splitrepo &&
		# a live layer covers the new graph layer, and the answer is exact
		rc_check 1 s4 &&
		ancestry_live_fired two-modes.tr
	)
'

test_expect_success 'a store that does not open is passed over for one below' '
	rm -rf splitshadow &&
	cp -R splitrepo splitshadow &&
	(
		cd splitshadow &&
		top=$(tail -n 1 "$graphdir/commit-graph-chain") &&
		printf "\000" >"$graphdir/graph-$top.ancestry" &&
		# The store of the layer below serves the commits it covers.
		mb_check 1 s3 s2 &&
		test_grep "\"key\":\"open-failed\",\"value\":\"too-small\"" \
			two-modes.tr &&
		ancestry_verify_fails "is truncated"
	)
'

test_expect_success 'rebuilding the ancestry store restores the fast path' '
	(
		cd splitrepo &&
		# A full rewrite (the path git gc / maintenance takes) re-keys the
		# ancestry store to the current graph and restores the count fast path.
		git commit-graph write --reachable --ancestry --no-progress &&
		git commit-graph verify --ancestry 2>err &&
		test_must_be_empty err &&
		rc_check 1 HEAD
	)
'

# A no-op "commit-graph write --split --ancestry" (nothing new to add) must
# still regenerate an ancestry store that a prior write left stale.
test_expect_success 'a no-op --split --ancestry rebuild refreshes a stale ancestry store' '
	git init splitlag &&
	(
		cd splitlag &&
		test_commit sl1 &&
		test_commit sl2 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_commit sl3 &&
		# a split write with --no-ancestry invalidates the ancestry store
		git commit-graph write --reachable --split=no-merge --no-ancestry \
			--no-progress &&
		git commit-graph verify --ancestry 2>err &&
		test_grep "the ancestry store covers 2 of 3 commits" err &&
		# a no-op split+ancestry rebuild (sl3 already graphed) must re-key it
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		git commit-graph verify --ancestry 2>err &&
		test_must_be_empty err &&
		rc_check 1 HEAD
	)
'

test_expect_success 'verify checks the stores below top layers without one' '
	git init verifybelow &&
	(
		cd verifybelow &&
		test_commit vb1 &&
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress &&
		test_commit vb2 &&
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress &&
		test_commit vb3 &&
		git commit-graph write --reachable --split=no-merge --no-ancestry \
			--no-progress &&
		git commit-graph verify --ancestry 2>err &&
		test_grep "covers 2 of 3 commits" err &&
		# a corrupt store below the top is still found
		mid=$(sed -n 2p "$graphdir/commit-graph-chain") &&
		chmod u+w "$graphdir/graph-$mid.ancestry" &&
		printf "\000" >>"$graphdir/graph-$mid.ancestry" &&
		test_must_fail git commit-graph verify --ancestry 2>err &&
		test_grep "malformed chunk table" err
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

test_expect_success 'implicit build stays quiet and never fails the write' '
	git init quietbuild &&
	(
		cd quietbuild &&
		test_commit q1 &&
		# generation v1 cannot build the ancestry store; implicit path must be quiet
		git -c commitGraph.writeAncestry=true -c commitGraph.generationVersion=1 \
			commit-graph write --reachable --no-progress 2>err &&
		test_must_be_empty err &&
		! ancestry_exists &&
		# explicit --ancestry on the same unbuildable repo warns but exits 0
		git -c commitGraph.generationVersion=1 \
			commit-graph write --reachable --ancestry --no-progress 2>err2 &&
		test_grep "lacks corrected commit dates" err2 &&
		test_line_count = 1 err2
	)
'

test_expect_success 'gc regenerates the ancestry store keyed to the fresh graph' '
	git init gcrepo &&
	(
		cd gcrepo &&
		test_commit gc1 &&
		test_commit gc2 &&
		git -c commitGraph.writeAncestry=true gc &&
		ancestry_exists &&
		git commit-graph verify --ancestry
	)
'

test_expect_success 'later writes and gc keep the ancestry store' '
	(
		cd gcrepo &&
		test_commit gc3 &&
		git commit-graph write --reachable --no-progress &&
		git commit-graph verify --ancestry &&
		rc_check 1 gc3 &&
		test_commit gc4 &&
		git gc &&
		git commit-graph verify --ancestry &&
		rc_check 1 gc4
	)
'

test_expect_success 'a --no-ancestry write leaves an existing ancestry store stale-rejected' '
	(
		cd gcrepo &&
		test_commit gc5 &&
		git commit-graph write --reachable --no-ancestry --no-progress &&
		rc_check 0 gc5 &&
		# with no store left, plain writes write none
		rm -f $graphdir/*.ancestry &&
		git commit-graph write --reachable --no-progress &&
		! ancestry_exists
	)
'

test_expect_success 'a held .lock skips the ancestry write up front, loudly' '
	git init lockrepo &&
	(
		cd lockrepo &&
		test_commit l1 &&
		test_commit l2 &&
		git commit-graph write --reachable --ancestry --no-progress &&
		lockfile="$(ancestry_file).lock" &&
		rm -f "$(ancestry_file)" &&
		: >"$lockfile" &&
		# config-implied write: skip stays quiet on stderr, datum fires
		GIT_TRACE2_EVENT="$PWD/lk.json" git -c commitGraph.writeAncestry=true \
			commit-graph write --reachable --no-progress 2>lkerr &&
		test_must_be_empty lkerr &&
		test_path_is_file .git/objects/info/commit-graph &&
		! ancestry_exists &&
		test_grep "\"key\":\"write-fallback\",\"value\":\"lock-held\"" lk.json &&
		test_grep ! "write-failed" lk.json &&
		# explicit --ancestry: same skip, but the lock file is NAMED
		git commit-graph write --reachable --ancestry --no-progress 2>lkerr2 &&
		test_grep "skipping the ancestry store, as .*\.lock. exists" lkerr2 &&
		test_grep "remove the file and try again" lkerr2 &&
		test_grep ! "could not be written" lkerr2 &&
		# lock released: the next write heals
		rm -f "$lockfile" &&
		git commit-graph write --reachable --ancestry --no-progress &&
		ancestry_exists
	)
'

test_expect_success POSIXPERM,SANITY 'an unwritable store directory is not a held lock' '
	test_when_finished "chmod u+w lockrepo/.git/objects/info/commit-graphs" &&
	(
		cd lockrepo &&
		rm -f $graphdir/* &&
		chmod a-w $graphdir &&
		GIT_TRACE2_EVENT="$PWD/perm.json" git commit-graph write \
			--reachable --ancestry --no-progress 2>err &&
		test_grep "unable to create" err &&
		test_grep ! "skipping the ancestry store" err &&
		test_grep ! "lock-held" perm.json &&
		! ancestry_exists
	)
'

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
		git commit-graph verify --ancestry &&
		# a later --changed-paths rewrite with --no-ancestry stale-rejects
		test_commit cp3 &&
		git commit-graph write --reachable --changed-paths --no-ancestry \
			--no-progress &&
		rc_check 0 cp3
	)
'

test_expect_success 'a shallow clone with no commit-graph stays on the classic walk' '
	rm -rf shallowsrc &&
	git init shallowsrc &&
	(
		cd shallowsrc &&
		test_commit sc1 &&
		test_commit sc2 &&
		test_commit sc3
	) &&
	git clone --depth=1 "file://$PWD/shallowsrc" shallowclone &&
	(
		cd shallowclone &&
		! ancestry_exists &&
		rc_check 0 HEAD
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

test_expect_success 'a deep history serves merge bases across checkpoints' '
	(
		cd deepspine &&
		mb_check 1 main side &&
		mb_check 1 main~100 side~10 &&
		mb_check 1 main~250 side
	)
'

test_expect_success 'a deep history counts tips across checkpoints' '
	(
		cd deepspine &&
		rc_check 1 main &&
		rc_check 1 side &&
		rc_check 1 HEAD
	)
'

# --- incremental delta builds -------------------------------------------------
#
# On a split commit-graph whose base layers already have ancestry files, an
# append builds the ancestry file of only the new top layer. The delta result
# must reconstruct the same values as a full rebuild.

test_expect_success 'an incremental append delta-builds the top layer' '
	git init incr &&
	(
		cd incr &&
		test_commit i1 &&
		test_commit i2 &&
		git branch -M main &&
		# 1-layer chain: the first ancestry write is necessarily a full build.
		ancestry_write_trace "$PWD/w1.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w1.tr")" = full &&
		# Append a layer that includes a two-parent merge.
		test_commit i3 &&
		git branch side &&
		test_commit i4 &&
		git checkout side &&
		test_commit s1 &&
		git checkout main &&
		git merge --no-ff -m merge side &&
		ancestry_write_trace "$PWD/w2.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w2.tr")" = delta &&
		test_line_count = 2 "$graphdir/commit-graph-chain" &&
		git commit-graph verify --ancestry &&
		# every commit still counts exactly via the fast path
		rc_check 1 HEAD &&
		rc_check 1 side &&
		rc_check 1 i1
	)
'

test_expect_success 'a delta-built ancestry store counts identically to a full rebuild' '
	(
		cd incr &&
		assert_delta_matches_full --split=no-merge
	)
'

test_expect_success 'a delta build with checkpoints matches a full rebuild' '
	git init incr-checkpoints &&
	(
		cd incr-checkpoints &&
		git config commitGraph.ancestryCheckpointSpacing 2 &&
		test_commit r1 &&
		test_commit r2 &&
		git branch -M main &&
		ancestry_write --split=no-merge &&
		test_commit r3 &&
		git checkout -b side r1 &&
		test_commit s1 &&
		git checkout main &&
		git merge --no-ff -m merge side &&
		test_commit r4 &&
		ancestry_write_trace "$PWD/w.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w.tr")" = delta &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 git commit-graph verify --ancestry &&
		assert_delta_matches_full --split=no-merge
	)
'

test_expect_success 'an octopus merge in the delta is counted exactly' '
	git init incr-octo &&
	(
		cd incr-octo &&
		test_commit o1 &&
		test_commit o2 &&
		git branch -M main &&
		ancestry_write_trace "$PWD/w1.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w1.tr")" = full &&
		# A three-parent (octopus) merge appended on top, whose parents
		# fork from o2, is delta-built too.
		tree=$(git rev-parse HEAD^{tree}) &&
		p0=$(git rev-parse HEAD) &&
		a=$(git commit-tree "$tree" -p "$p0" -m a) &&
		b=$(git commit-tree "$tree" -p "$p0" -m b) &&
		c=$(git commit-tree "$tree" -p "$p0" -m c) &&
		octo=$(git commit-tree "$tree" -p "$a" -p "$b" -p "$c" -m octo) &&
		git update-ref refs/heads/main "$octo" &&
		git update-ref refs/heads/ba "$a" &&
		git update-ref refs/heads/bb "$b" &&
		git update-ref refs/heads/bc "$c" &&
		ancestry_write_trace "$PWD/w2.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w2.tr")" = delta &&
		git commit-graph verify --ancestry &&
		assert_delta_matches_full --split=no-merge &&
		rc_check 1 "$octo" &&
		rc_check 1 HEAD
	)
'

test_expect_success 'a missing base layer ancestry file falls back, then engages once fresh' '
	git init incr-base &&
	(
		cd incr-base &&
		test_commit m1 &&
		test_commit m2 &&
		git branch -M main &&
		# Base layer written WITHOUT --ancestry: no base layer ancestry file exists.
		git commit-graph write --reachable --split=no-merge --no-progress &&
		test_commit m3 &&
		test_commit m4 &&
		# Append WITH --ancestry: the base file is missing, so a full rebuild.
		ancestry_write_trace "$PWD/w1.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w1.tr")" = full &&
		git commit-graph verify --ancestry &&
		# The store is now fresh, so the next append delta-builds.
		test_commit m5 &&
		ancestry_write_trace "$PWD/w2.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w2.tr")" = delta &&
		git commit-graph verify --ancestry &&
		rc_check 1 HEAD
	)
'

test_expect_success 'a deep chain delta-builds each append and counts across layers' '
	git init incr-deep &&
	(
		cd incr-deep &&
		test_commit d1 &&
		test_commit d2 &&
		git branch -M main &&
		ancestry_write_trace "$PWD/w0.tr" --split=no-merge &&
		: >paths &&
		for k in 1 2 3
		do
			test_commit "layer$k-a" &&
			git branch "br$k" &&
			test_commit "layer$k-main" &&
			git checkout "br$k" &&
			test_commit "layer$k-side" &&
			git checkout main &&
			git merge --no-ff -m "merge$k" "br$k" &&
			ancestry_write_trace "$PWD/w$k.tr" --split=no-merge &&
			ancestry_build_path "$PWD/w$k.tr" >>paths || exit 1
		done &&
		test_line_count = 3 paths &&
		test_grep ! -v delta paths &&
		test_line_count = 4 "$graphdir/commit-graph-chain" &&
		git commit-graph verify --ancestry &&
		rc_check 1 HEAD &&
		rc_check 1 d1 &&
		rc_check 1 br1 &&
		rc_check 1 br2 &&
		rc_check 1 br3
	)
'

# Every store annotates a layer of the chain, and the top layer has one.
ancestry_stores_in_chain () {
	ls "$graphdir" | sed -n "s/^graph-\(.*\)\.ancestry$/\1/p" >stores &&
	sort "$graphdir/commit-graph-chain" >layers &&
	comm -23 stores layers >orphans &&
	test_must_be_empty orphans &&
	test_grep "^$(tail -n 1 "$graphdir/commit-graph-chain")\$" stores
}

test_expect_success 'merging graph layers rebuilds the merged span only' '
	git init layer-merge &&
	(
		cd layer-merge &&
		test_commit_bulk --id=base 8 &&
		git branch -M main &&
		ancestry_write --split &&
		test_commit one &&
		ancestry_write --split &&
		test_line_count = 2 $graphdir/commit-graph-chain &&
		old=$(tail -n 1 $graphdir/commit-graph-chain) &&
		# The two new commits are at least half the top layer, so the
		# write merges them with it, but not with the base layer.
		git checkout -b side &&
		test_commit side &&
		git checkout main &&
		git merge --no-ff -m merge side &&
		ancestry_write_trace "$PWD/w1.tr" --split &&
		test_line_count = 2 $graphdir/commit-graph-chain &&
		test_path_is_missing $graphdir/graph-$old.ancestry &&
		test "$(ancestry_build_path "$PWD/w1.tr")" = delta &&
		ancestry_stores_in_chain &&
		git commit-graph verify --ancestry &&
		rc_check 1 HEAD &&
		rc_check 1 side &&
		# Now every layer merges into one, with no store below it.
		test_commit_bulk --id=more 5 &&
		ancestry_write_trace "$PWD/w2.tr" --split &&
		test_line_count = 1 $graphdir/commit-graph-chain &&
		test "$(ancestry_build_path "$PWD/w2.tr")" = full &&
		ancestry_stores_in_chain &&
		test_line_count = 1 stores &&
		git commit-graph verify --ancestry &&
		rc_check 1 HEAD &&
		rc_check 1 side
	)
'

test_expect_success '--split=replace rebuilds the store and expires the old ones' '
	git init split-replace &&
	(
		cd split-replace &&
		test_commit r1 &&
		test_commit r2 &&
		ancestry_write --split=no-merge &&
		test_commit r3 &&
		ancestry_write --split=no-merge &&
		test_line_count = 2 $graphdir/commit-graph-chain &&
		ancestry_write_trace "$PWD/w.tr" --split=replace &&
		test_line_count = 1 $graphdir/commit-graph-chain &&
		test "$(ancestry_build_path "$PWD/w.tr")" = full &&
		ancestry_stores_in_chain &&
		test_line_count = 1 stores &&
		git commit-graph verify --ancestry &&
		rc_check 1 HEAD
	)
'

test_expect_success 'a merged-away layer keeps its store until its graph expires' '
	git init expire-merged &&
	(
		cd expire-merged &&
		test_commit_bulk --id=base 8 &&
		ancestry_write --split &&
		test_commit one &&
		ancestry_write --split &&
		old=$(tail -n 1 $graphdir/commit-graph-chain) &&
		test_commit two &&
		test_commit three &&
		ancestry_write --split --expire-time="2019-01-01 12:00 -05:00" &&
		test_grep ! $old $graphdir/commit-graph-chain &&
		test_path_is_file $graphdir/graph-$old.graph &&
		test_path_is_file $graphdir/graph-$old.ancestry &&
		git commit-graph verify --ancestry &&
		rc_check 1 HEAD &&
		test_commit four &&
		ancestry_write --split &&
		test_path_is_missing $graphdir/graph-$old.graph &&
		test_path_is_missing $graphdir/graph-$old.ancestry &&
		rc_check 1 HEAD
	)
'

test_expect_success 'a delta with several merges (incl. criss-cross) matches a full rebuild' '
	git init incr-cross &&
	(
		cd incr-cross &&
		test_commit a1 &&
		test_commit a2 &&
		test_commit a3 &&
		git branch -M main &&
		# base layer with an ancestry file so the append can delta-build
		ancestry_write_trace "$PWD/w1.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w1.tr")" = full &&
		# two branches off a3, then two independent merges of the same pair
		# (each with the single shared base a3) ...
		git checkout -b left main &&
		test_commit l1 &&
		git checkout -b right main &&
		test_commit r1 &&
		git checkout -b ml left &&
		git merge --no-ff -m ml right &&
		git checkout -b mr right &&
		git merge --no-ff -m mr left &&
		# ... and a criss-cross merge whose two parents (ml, mr) have TWO
		# incomparable merge bases {l1, r1}, exercising inclusion-exclusion.
		git checkout -b mm ml &&
		git merge --no-ff -m mm mr &&
		# plus a deeper simple merge whose base a1 is several commits down.
		git checkout -b feat a1 &&
		test_commit f1 &&
		git checkout main &&
		git merge --no-ff -m mainfeat feat &&
		# all of the above land in one new top layer, which one delta
		# build covers.
		ancestry_write_trace "$PWD/w2.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w2.tr")" = delta &&
		git commit-graph verify --ancestry &&
		assert_delta_matches_full --split=no-merge &&
		# exact counts across the criss-cross and the deep merge
		rc_check 1 mm &&
		rc_check 1 mr &&
		rc_check 1 ml &&
		rc_check 1 main
	)
'

test_expect_success 'a write that adds no commits rebuilds a missing store' '
	git init incr-nothing &&
	(
		cd incr-nothing &&
		test_commit n1 &&
		test_commit n2 &&
		git commit-graph write --reachable --split=no-merge --ancestry &&
		test_commit n3 &&
		git commit-graph write --reachable --split=no-merge --ancestry &&
		rm -f "$(ancestry_file)" &&
		git commit-graph write --stdin-commits --split=no-merge \
			--ancestry --no-progress </dev/null &&
		ancestry_exists &&
		rc_check 1 HEAD
	)
'

test_expect_success 'a delta merge of a base branch past a checkpoint counts exactly' '
	for spacing in 2 3 4 5
	do
		rm -rf incr-cp &&
		git init incr-cp &&
		(
			cd incr-cp &&
			git config commitGraph.ancestryCheckpointSpacing $spacing &&
			test_commit a1 &&
			git branch -M main &&
			git checkout -q -b y a1 &&
			test_commit y1 &&
			test_commit y2 &&
			git checkout -q -b side a1 &&
			test_commit s1 &&
			git merge -q --no-ff -m s2 y &&
			for i in 3 4 5 6 7 8
			do
				test_commit s$i || return 1
			done &&
			git checkout -q main &&
			for i in 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16
			do
				test_commit a$i || return 1
			done &&
			ancestry_write_trace "$PWD/w1.tr" --split=no-merge &&
			# the merge folds side, a covered branch whose walk
			# passes commits above a checkpoint on its chain
			git merge -q --no-ff -m m side &&
			ancestry_write_trace "$PWD/w2.tr" --split=no-merge &&
			test "$(ancestry_build_path "$PWD/w2.tr")" = delta &&
			GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 git commit-graph verify --ancestry &&
			rc_check 1 HEAD
		) || return 1
	done
'

test_expect_success 'a delta merge of a new branch on a base merge counts exactly' '
	git init incr-newside &&
	(
		cd incr-newside &&
		test_commit a1 &&
		git branch -M main &&
		git checkout -b s a1 &&
		test_commit s1 &&
		git checkout -b t a1 &&
		test_commit t1 &&
		git checkout s &&
		git merge --no-ff -m b t &&
		git checkout main &&
		for i in 2 3 4 5 6 7 8
		do
			test_commit a$i || return 1
		done &&
		ancestry_write_trace "$PWD/w1.tr" --split=no-merge &&
		# The new merge folds a new branch that continues the chain of
		# the base merge b, whose other parent t1 main does not reach.
		git checkout s &&
		test_commit x1 &&
		test_commit x2 &&
		git checkout main &&
		test_commit m1 &&
		git merge --no-ff -m mm s &&
		ancestry_write_trace "$PWD/w2.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w2.tr")" = delta &&
		assert_delta_matches_full --split=no-merge &&
		rc_check 1 main
	)
'

test_expect_success 'a delta merge of a long-lived base branch counts exactly' '
	git init incr-oldbase &&
	(
		cd incr-oldbase &&
		# A long mainline and a side branch forked early, both in the
		# base layer; only the merge lands in the delta. Its merge base
		# b1 is deep in the base, so folding feat into the merge must not
		# count the ancestors of b1 twice.
		test_commit b0 &&
		test_commit b1 &&
		for i in 2 3 4 5 6 7 8 9
		do
			test_commit "b$i" || exit 1
		done &&
		git branch -M main &&
		git checkout -b feat b1 &&
		test_commit f0 &&
		test_commit f1 &&
		test_commit f2 &&
		git checkout main &&
		# base layer: full build over every commit written so far
		ancestry_write_trace "$PWD/w1.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w1.tr")" = full &&
		# merge the long-diverged branch; its merge base b1 is deep in the base
		git merge --no-ff -m mergefeat feat &&
		ancestry_write_trace "$PWD/w2.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w2.tr")" = delta &&
		git commit-graph verify --ancestry &&
		assert_delta_matches_full --split=no-merge &&
		# exact counts across the merge and the deep, ref-pinned merge base
		rc_check 1 main &&
		rc_check 1 b1 &&
		rc_check 1 feat
	)
'

test_expect_success 'an octopus with distinct parent merge bases counts exactly' '
	git init incr-octo-deep &&
	(
		cd incr-octo-deep &&
		test_commit d0 &&
		test_commit d1 &&
		test_commit d2 &&
		test_commit d3 &&
		git branch -M main &&
		# side branches forked from DIFFERENT mainline points, so the octopus
		# parents have distinct pairwise merge bases (d1, d2). This exercises
		# the incremental union across parents (mbset does not collapse to a
		# single base), not just the shared-base fast path.
		git checkout -b ba d1 && test_commit a1 && test_commit a2 &&
		git checkout -b bb d2 && test_commit b1 && test_commit b2 &&
		git checkout -b bc d3 && test_commit c1 &&
		git checkout main &&
		# base layer full build with every branch present
		ancestry_write_trace "$PWD/w1.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w1.tr")" = full &&
		# append the octopus in a new layer -> delta build resolves it
		tree=$(git rev-parse main^{tree}) &&
		octo=$(git commit-tree "$tree" -p main -p ba -p bb -p bc -m octo) &&
		git update-ref refs/heads/main "$octo" &&
		ancestry_write_trace "$PWD/w2.tr" --split=no-merge &&
		test "$(ancestry_build_path "$PWD/w2.tr")" = delta &&
		git commit-graph verify --ancestry &&
		assert_delta_matches_full --split=no-merge &&
		rc_check 1 "$octo" &&
		rc_check 1 ba &&
		rc_check 1 bb
	)
'

test_expect_success PERL_TEST_HELPERS 'corrupt base CHAIN values make a delta append fall back' '
	git init dcorrupt &&
	(
		cd dcorrupt &&
		test_commit dc1 &&
		test_commit dc2 &&
		test_commit dc3 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		ancestry_widths &&
		# corrupt the entry the append will read -- the first parent
		# (dc3) of the coming delta commit; unread base entries are
		# a matter for the verifier, not for the append. An all-ones
		# chain tail is far out of range for a 3-commit base.
		ppos=$(ancestry_graph_pos dc3) &&
		w=$(ancestry_walk_index "$ppos") &&
		set -- $(ancestry_chain_get "$w") &&
		ancestry_chain_set "$w" $(( (1 << (A_CB - A_CPB - 3)) - 1 )) "$2" "$3" &&
		test_commit dc4 &&
		# the graph append succeeds; the ancestry append rejects the
		# corrupt base, tracing the reason, and builds in full instead
		GIT_TRACE2_EVENT="$PWD/w.json" \
			git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_grep "\"key\":\"write-fallback\",\"value\":\"corrupt-base\"" w.json &&
		ls $graphdir/*.ancestry >ancestry.list &&
		test_grep "\"key\":\"full-build\"" w.json &&
		test_line_count = 2 ancestry.list &&
		git commit-graph verify --ancestry
	)
'

test_expect_success PERL_TEST_HELPERS 'a base count out of range makes a delta append fall back' '
	git init dcount &&
	(
		cd dcount &&
		test_commit dn1 &&
		test_commit dn2 &&
		test_commit dn3 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		# zero the count of dn3, the parent of the coming delta commit,
		# in the third slot of the linear base
		ancestry_widths &&
		ancestry_bits_set CNTS 2 "$A_PB" 0 &&
		ancestry_fixup_checksum &&
		test_commit dn4 &&
		GIT_TRACE2_EVENT="$PWD/w.json" \
			git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_grep "\"key\":\"write-fallback\",\"value\":\"corrupt-base\"" w.json &&
		ls $graphdir/*.ancestry >ancestry.list &&
		test_grep "\"key\":\"full-build\"" w.json &&
		test_line_count = 2 ancestry.list &&
		git commit-graph verify --ancestry
	)
'

test_expect_success PERL_TEST_HELPERS 'base counts summing above the total make a delta append fall back' '
	git init dsum &&
	(
		cd dsum &&
		test_commit r &&
		git checkout -q -b side &&
		test_commit s1 &&
		git checkout -q -b main r &&
		test_commit m1 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		# three for s1 and m1, so that a merge of both counts five of four
		ancestry_widths &&
		for slot in 0 1 2
		do
			if test "$(ancestry_bits_get CNTS $slot "$A_PB")" = 2
			then
				ancestry_bits_set CNTS $slot "$A_PB" 3 || return 1
			fi || return 1
		done &&
		ancestry_fixup_checksum &&
		git merge -q --no-ff -m merge side &&
		GIT_TRACE2_EVENT="$PWD/w.json" \
			git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_grep "\"key\":\"write-fallback\",\"value\":\"corrupt-base\"" w.json
	)
'

test_expect_success PERL_TEST_HELPERS 'a merge parent with a base chain ID out of range makes a delta append fall back' '
	git init dmcorrupt &&
	(
		cd dmcorrupt &&
		test_commit dm1 &&
		test_commit dm2 &&
		test_commit dm3 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		# the base is one chain, so chain ID 1 is in range for the
		# whole graph but not for the base
		ppos=$(ancestry_graph_pos dm2) &&
		w=$(ancestry_walk_index "$ppos") &&
		set -- $(ancestry_chain_get "$w") &&
		ancestry_chain_set "$w" 1 "$2" "$3" &&
		test_commit dm4 &&
		m=$(git commit-tree -p dm4 -p dm2 -m merge "dm4^{tree}") &&
		git update-ref refs/heads/merged "$m" &&
		GIT_TRACE2_EVENT="$PWD/w.json" \
			git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_grep "\"key\":\"write-fallback\",\"value\":\"corrupt-base\"" w.json &&
		# the retry builds in full, and the result verifies
		test_grep "\"full-build\"" w.json &&
		git commit-graph verify --ancestry
	)
'

test_expect_success PERL_TEST_HELPERS 'a duplicated base chain coordinate declines the append' '
	git init dupcoord &&
	(
		cd dupcoord &&
		test_commit e1 &&
		test_commit e2 &&
		test_commit e3 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		ancestry_header &&
		# find the CHAIN entries holding chain positions 2 and 3 and
		# copy the head coordinate over the position-2 commit: an
		# in-range corruption the value guards cannot see
		i=0 &&
		src= &&
		dst= &&
		while test "$i" -lt "$AH_NUM"
		do
			cp=$(ancestry_chain_get "$i" | cut -d" " -f2) &&
			if test "$cp" = 3
			then
				src=$i
			elif test "$cp" = 2
			then
				dst=$i
			fi &&
			i=$(( i + 1 )) || exit 1
		done &&
		test -n "$src" &&
		test -n "$dst" &&
		tail3=$(ancestry_chain_get "$src" | cut -d" " -f1) &&
		flags=$(ancestry_chain_get "$dst" | cut -d" " -f3) &&
		ancestry_chain_set "$dst" "$tail3" 3 "$flags" &&
		# a child on each of the two commits that now claim the head:
		# both would extend the same chain to the same position
		git branch b3 e3 &&
		git branch b2 e2 &&
		git checkout -q b3 &&
		test_commit c4 &&
		git checkout -q b2 &&
		test_commit c5 &&
		GIT_TRACE2_EVENT="$PWD/dc.json" \
			git commit-graph write --reachable --split=no-merge \
				--ancestry --no-progress &&
		test_grep "\"key\":\"write-fallback\",\"value\":\"corrupt-base\"" dc.json &&
		ls $graphdir/*.ancestry >ancestry.list &&
		test_grep "\"key\":\"full-build\"" dc.json &&
		test_line_count = 2 ancestry.list &&
		git commit-graph verify --ancestry
	)
'

test_expect_success 'layers keep their own checkpoint spacing across a chain' '
	git init mixedk &&
	(
		cd mixedk &&
		test_commit m1 &&
		test_commit m2 &&
		test_commit m3 &&
		git branch -M main &&
		git config commitGraph.ancestryCheckpointSpacing 1 &&
		git commit-graph write --reachable --split=no-merge \
			--ancestry --no-progress &&
		# append under a different spacing: K is a per-layer header
		# field, and reconstruction bounds replay by the K of the
		# owning layer
		git config commitGraph.ancestryCheckpointSpacing 4 &&
		git checkout -b mkside m1 &&
		test_commit mk1 &&
		git checkout main &&
		git merge --no-ff -m merge mkside &&
		test_commit m4 &&
		test_commit m5 &&
		test_commit m6 &&
		GIT_TRACE2_EVENT="$PWD/w.json" \
			git commit-graph write --reachable --split=no-merge \
				--ancestry --no-progress &&
		test "$(ancestry_build_path "$PWD/w.json")" = delta &&
		base_graph=$(head -n 1 "$graphdir/commit-graph-chain") &&
		tip_graph=$(tail -n 1 "$graphdir/commit-graph-chain") &&
		test "$(ancestry_layer_field 8 4 "" "$graphdir/graph-$base_graph.ancestry")" = 1 &&
		test "$(ancestry_layer_field 8 4 "" "$graphdir/graph-$tip_graph.ancestry")" = 4 &&
		GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 git commit-graph verify --ancestry &&
		rc_check 1 HEAD &&
		assert_delta_matches_full --split=no-merge
	)
'

test_expect_success 'setup a delta layer over a base store' '
	git init swapped-base &&
	(
		cd swapped-base &&
		git config commitGraph.ancestryLiveLimit 0 &&
		test_commit v1 &&
		test_commit v2 &&
		test_commit v3 &&
		git branch -M main &&
		# keep a second, equally valid store of the base layer
		git config commitGraph.ancestryCheckpointSpacing 3 &&
		ancestry_write --split=no-merge &&
		cp "$(ancestry_file)" ../other-cover.ancestry &&
		rm -f "$(ancestry_file)" &&
		git config commitGraph.ancestryCheckpointSpacing 2 &&
		ancestry_write --split=no-merge &&
		ancestry_file >../base-store &&
		test_commit v4 &&
		ancestry_write_trace "$PWD/w.tr" --split=no-merge &&
		test "$(ancestry_build_path w.tr)" = delta &&
		git commit-graph verify --ancestry
	)
'

test_expect_success 'a delta layer is rejected over a replaced base store' '
	(
		cd swapped-base &&
		cp ../other-cover.ancestry swap.tmp &&
		mv -f swap.tmp "$(cat ../base-store)" &&
		# The store below still serves its own layer; main is above it.
		mb_each --walk main refs/ &&
		test_grep "\"key\":\"open-failed\",\"value\":\"cover-key\"" \
			mb-each.tr &&
		mb_check 1 v3 v2
	)
'

test_expect_success PERL_TEST_HELPERS 'a delta checkpoint may delta against a checkpoint in a file below' '
	git init crossdelta &&
	(
		cd crossdelta &&
		git config commitGraph.ancestryCheckpointSpacing 4 &&
		dag_commit refs/xd/m0 &&
		dag_commit refs/xd/s1 refs/xd/m0 &&
		dag_commit refs/xd/s2 refs/xd/s1 &&
		dag_commit refs/xd/m1 refs/xd/m0 refs/xd/s2 &&
		for i in $(test_seq 2 12)
		do
			dag_commit refs/xd/m$i refs/xd/m$((i - 1)) || return 1
		done &&
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress &&
		for i in $(test_seq 13 24)
		do
			dag_commit refs/xd/m$i refs/xd/m$((i - 1)) || return 1
		done &&
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress &&
		lower=$graphdir/graph-$(head -n 1 $graphdir/commit-graph-chain).ancestry &&

		# the first delta checkpoint of the top file deltas against a
		# checkpoint of its own
		set -- $(ancestry_chunk DCKD) &&
		pred_off=$(( $1 + 4 )) &&
		base=$(ancestry_layer_field 4 4) &&
		test $(ancestry_be $pred_off 4) -ge $base &&

		# the linear history above the merge changes only the main
		# chain, so the record deltas against any checkpoint on it
		# below; the walk visits the main chain first, so the lowest
		# checkpoint walk index of the file below is on it
		q=$(ancestry_be $(ancestry_chunk_offset FCKI "" "$lower") 4 "" "$lower") &&
		if test $(ancestry_chunk_size DCKI "" "$lower") -gt 0
		then
			d=$(ancestry_be $(ancestry_chunk_offset DCKI "" "$lower") 4 "" "$lower") &&
			if test $d -lt $q
			then
				q=$d
			fi
		fi &&
		test $q -lt $base &&
		chmod u+w "$(ancestry_file)" &&
		ancestry_mutate $pred_off $(printf "%08x" $q) &&
		ancestry_fixup_checksum &&

		git commit-graph verify --ancestry &&
		ancestry_two_modes --kind=ahead_behind for-each-ref \
			--format="%(refname) %(ahead-behind:refs/xd/s2)" "refs/xd/m*" &&
		test "$(ancestry_stat two-modes.tr declined)" = 0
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
		ancestry_two_modes --walk --kind=merge_base merge-base side HEAD &&
		rc_check 0 HEAD &&
		ancestry_verify_fails "chunk of the wrong size"
	)
'

test_expect_success 'expiry removes a store orphaned by a monolithic rewrite' '
	git init expire-orphan &&
	(
		cd expire-orphan &&
		test_commit o1 &&
		test_commit o2 &&
		ancestry_write &&
		old_ancestry=$(ancestry_file) &&
		# A new commit changes the monolithic graph checksum: the old
		# store is keyed to a checksum that names neither a .graph layer
		# nor the current commit-graph file, so expiry removes it.
		test_commit o3 &&
		ancestry_write &&
		test_path_is_missing "$old_ancestry" &&
		# the fresh store survives the same expiry
		ancestry_exists &&
		git commit-graph verify --ancestry
	)
'

test_expect_success 'expiry keeps the store of an unchanged monolithic graph' '
	git init monokeep &&
	(
		cd monokeep &&
		test_commit u1 &&
		test_commit u2 &&
		ancestry_write &&
		store=$(ancestry_file) &&
		# Rewriting the same history yields the same checksum, so the
		# store stays fresh and the write does not rebuild it.
		ancestry_write_trace "$PWD/u.tr" &&
		test "$(ancestry_build_path "$PWD/u.tr")" = none &&
		test_path_is_file "$store" &&
		git commit-graph verify --ancestry
	)
'

test_expect_success 'a write heals a mid-chain hole with one bounded span' '
	git init mid-chain-hole &&
	(
		cd mid-chain-hole &&
		test_commit m1 &&
		test_commit m2 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_commit m3 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_commit m4 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_line_count = 3 $graphdir/commit-graph-chain &&
		# Delete the ancestry file of the middle layer: every layer above
		# the hole stops assembling.
		mid=$(sed -n 2p $graphdir/commit-graph-chain) &&
		rm -f "$graphdir/graph-$mid.ancestry" &&
		test_commit m5 &&
		GIT_TRACE2_EVENT="$PWD/w.json" \
			git commit-graph write --reachable --split=no-merge \
				--ancestry --no-progress &&
		# healed by ONE delta span from the deepest intact boundary
		test "$(ancestry_build_path w.json)" = delta &&
		git commit-graph verify --ancestry &&
		ancestry_values >healed.vals &&
		# ... and the healed store serves the same values as a
		# from-scratch rebuild
		rm -f $graphdir/graph-*.ancestry &&
		git commit-graph write --reachable --ancestry --no-progress &&
		ancestry_values >full.vals &&
		test_cmp full.vals healed.vals
	)
'

test_expect_success 'a missing tip layer ancestry store leaves the base serving' '
	git init tip-hole &&
	(
		cd tip-hole &&
		git config commitGraph.ancestryLiveLimit 0 &&
		test_commit p1 &&
		test_commit p2 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		test_commit p3 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress &&
		# Delete only the ancestry file of the tip layer: the base still
		# covers [0, B) and readers must keep serving it, declining
		# only positions above the boundary, pair by pair.
		tip=$(tail -n 1 $graphdir/commit-graph-chain) &&
		rm -f "$graphdir/graph-$tip.ancestry" &&
		mb_check 1 p2 p1 &&
		mb_check 0 p3 p1 &&
		rc_check 1 p2 &&
		rc_check 0 p3 &&
		# a mixed ahead-behind batch stays exact: served pairs from the
		# partial chain, the tip pair from the sub-walk
		ancestry_two_modes for-each-ref \
			--format="%(objectname) %(ahead-behind:p1)"
	)
'

# --- maintenance --------------------------------------------------------------

test_expect_success 'post-push auto maintenance builds graph and ancestry' '
	git init --bare server.git &&
	git -C server.git config commitGraph.writeAncestry true &&
	git -C server.git config maintenance.commit-graph.auto 1 &&
	git init client &&
	(
		cd client &&
		test_commit h1 &&
		test_commit h2 &&
		git push ../server.git HEAD:refs/heads/main
	) &&
	# the auto maintenance that receive-pack spawns after the push finds
	# un-graphed commits and writes the graph with its store
	test_path_is_file server.git/objects/info/commit-graphs/commit-graph-chain &&
	ancestry_exists server.git &&
	git -C server.git commit-graph verify --ancestry
'

test_expect_success 'a missing store alone triggers the auto commit-graph task' '
	# Everything is fresh and nothing new was pushed: the auto condition
	# stays quiet. Backdate the chain so a same-second rewrite cannot
	# hide behind mtime granularity.
	test-tool chmtime =-5 server.git/objects/info/commit-graphs/commit-graph-chain &&
	old_mtime=$(test-tool chmtime --get server.git/objects/info/commit-graphs/commit-graph-chain) &&
	git -C server.git maintenance run --auto --task=commit-graph &&
	test "$(test-tool chmtime --get server.git/objects/info/commit-graphs/commit-graph-chain)" = "$old_mtime" &&
	# Delete the ancestry store. With no un-graphed commits, only the
	# staleness check can trigger the task.
	rm -f server.git/objects/info/commit-graphs/graph-*.ancestry &&
	git -C server.git maintenance run --auto --task=commit-graph &&
	ancestry_exists server.git &&
	git -C server.git commit-graph verify --ancestry
'

test_expect_success 'auto maintenance does not rewrite a graph whose store it cannot build' '
	git init generation-v1 &&
	(
		cd generation-v1 &&
		test_commit t1 &&
		test_commit t2 &&
		git config commitGraph.generationVersion 1 &&
		git config commitGraph.writeAncestry true &&
		git config maintenance.commit-graph.auto 1 &&
		# the write itself refuses the ancestry store (no corrected dates)
		git commit-graph write --reachable --no-progress &&
		! ancestry_exists &&
		# the store can never be built, so the auto condition must not
		# treat it as stale, or every maintenance run rewrites the graph
		GIT_TRACE2_EVENT="$PWD/mt.json" \
			git maintenance run --auto --task=commit-graph &&
		test_grep ! "\"git\",\"commit-graph\",\"write\"" mt.json &&
		! ancestry_exists &&
		# a new commit makes the same run write the graph
		git config maintenance.auto false &&
		test_commit t3 &&
		GIT_TRACE2_EVENT="$PWD/mt2.json" \
			git maintenance run --auto --task=commit-graph &&
		test_grep "\"git\",\"commit-graph\",\"write\"" mt2.json &&
		! ancestry_exists
	)
'

test_expect_success PERL_TEST_HELPERS 'maintenance rebuilds over a corrupt base store in full' '
	git init retry &&
	(
		cd retry &&
		# keep commits from running the commit-graph task themselves
		git config maintenance.auto false &&
		test_commit k1 &&
		test_commit k2 &&
		test_commit k3 &&
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress &&
		# zero the count of k3, the parent of the coming commit, so
		# that appending to this store fails
		ancestry_widths &&
		ancestry_bits_set CNTS 2 "$A_PB" 0 &&
		ancestry_fixup_checksum &&
		test_commit k4 &&
		git config commitGraph.writeAncestry true &&
		git config maintenance.commit-graph.auto 1 &&
		GIT_TRACE2_EVENT="$PWD/first.tr" \
			git maintenance run --auto --task=commit-graph &&
		test_grep "\"git\",\"commit-graph\",\"write\"" first.tr &&
		test_grep "\"value\":\"corrupt-base\"" first.tr &&
		test_grep "\"key\":\"full-build\"" first.tr &&
		git commit-graph verify --ancestry &&
		GIT_TRACE2_EVENT="$PWD/again.tr" \
			git maintenance run --auto --task=commit-graph &&
		test_grep ! "\"git\",\"commit-graph\",\"write\"" again.tr
	)
'

test_expect_success 'a lock left behind stops retries until its layer expires' '
	git init leftlock &&
	(
		cd leftlock &&
		git config maintenance.auto false &&
		test_commit l1 &&
		git commit-graph write --reachable --split --ancestry --no-progress &&
		test_commit l2 &&
		git commit-graph write --reachable --split=no-merge --no-ancestry \
			--no-progress &&
		lock=$graphdir/graph-$(ancestry_graph_hash).ancestry.lock &&
		>"$lock" &&
		git config commitGraph.writeAncestry true &&
		git config maintenance.commit-graph.auto 1 &&
		GIT_TRACE2_EVENT="$PWD/held.tr" \
			git maintenance run --auto --task=commit-graph &&
		test_grep ! "\"git\",\"commit-graph\",\"write\"" held.tr &&
		# without the lock, the same run writes; then restore the lock
		mv "$lock" lock.saved &&
		GIT_TRACE2_EVENT="$PWD/free.tr" \
			git maintenance run --auto --task=commit-graph &&
		test_grep "\"git\",\"commit-graph\",\"write\"" free.tr &&
		mv lock.saved "$lock" &&
		# a running build may hold a fresh lock; an old one is left behind
		first=$(head -n 1 $graphdir/commit-graph-chain) &&
		fresh=$graphdir/graph-$first.ancestry.lock &&
		>"$fresh" &&
		test-tool chmtime =-7200 "$lock" &&
		test_commit l3 &&
		git commit-graph write --reachable --split=replace --no-progress &&
		test_path_is_missing "$lock" &&
		test_path_is_file "$fresh" &&
		ancestry_exists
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
		assert_ab_equiv refs/cs/root refs/cs &&
		# ... and a nonsensical value falls back to the default
		rm -f "$(ancestry_file)" &&
		git -c commitGraph.ancestryCheckpointSpacing=0 \
			commit-graph write --reachable --ancestry --no-progress &&
		ancestry_header &&
		test "$AH_K" = 2048 &&
		git commit-graph verify --ancestry
	)
'

test_expect_success 'delta-coded checkpoints serve and verify under tiny spacing' '
	git init ckdelta &&
	(
		cd ckdelta &&
		# The default checkpoint spacing (2048) means small test graphs
		# get no checkpoints at all; a tiny spacing forces
		# real checkpoints stored as deltas, exercising the
		# materialization path reads and verify depend on.
		dag_linear dc 30 &&
		dag_crisscross dx &&
		git -c commitGraph.ancestryCheckpointSpacing=4 \
			commit-graph write --reachable --ancestry --no-progress &&
		ancestry_header &&
		test "$AH_NCK" -gt 4 &&
		git commit-graph verify --ancestry &&
		assert_lr_equiv refs/dc/c5 refs/dc/tip &&
		assert_ab_equiv refs/dc/root refs/dc &&
		ancestry_two_modes --kind=merge_base \
			merge-base --all refs/dx/t1 refs/dx/t2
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

test_expect_success 'a fork serves purely from the alternate store' '
	git init shared1 &&
	(
		cd shared1 &&
		test_commit a1 &&
		git branch side &&
		test_commit a2 &&
		git checkout -q side &&
		test_commit a3 &&
		git commit-graph write --reachable --ancestry --no-progress
	) &&
	git init fork1 &&
	echo "$PWD/shared1/.git/objects" >fork1/.git/objects/info/alternates &&
	trunk_oid=$(git -C shared1 rev-parse master) &&
	git -C fork1 update-ref refs/heads/trunk "$trunk_oid" &&
	side_oid=$(git -C shared1 rev-parse side) &&
	git -C fork1 update-ref refs/heads/side "$side_oid" &&
	(
		cd fork1 &&
		ancestry_two_modes for-each-ref \
			--format="%(refname) %(ahead-behind:refs/heads/trunk)" refs/heads
	)
'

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
	git -C od-shared commit-graph verify --ancestry &&
	(
		cd od-shared &&
		ancestry_two_modes --kind=count rev-list --count HEAD
	)
'

test_expect_success 'verify --object-dir checks parents in the graph it verifies' '
	git init od-net &&
	(
		cd od-net &&
		test_commit_bulk --id=n1 5 &&
		git commit-graph write --reachable --split=no-merge --ancestry \
			--no-progress &&
		test_commit_bulk --id=n2 3 &&
		git commit-graph write --reachable --split=no-merge \
			--no-ancestry --no-progress &&
		test_commit_bulk --id=n3 2 &&
		# This store spans the two top graph layers.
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

test_expect_success 'a fork writes no store for its alternate'"'"'s layers' '
	git init shared2 &&
	(
		cd shared2 &&
		test_commit b1 &&
		test_commit b2 &&
		git commit-graph write --reachable --split --no-ancestry \
			--no-progress
	) &&
	git init fork2 &&
	echo "$PWD/shared2/.git/objects" >fork2/.git/objects/info/alternates &&
	main_oid=$(git -C shared2 rev-parse HEAD) &&
	git -C fork2 update-ref refs/heads/main "$main_oid" &&
	(
		cd fork2 &&
		git config commitGraph.writeAncestry true &&
		git config maintenance.commit-graph.auto 1 &&
		# Like the commit graph, which writes no layer here, the fork
		# leaves the stores of the alternate'"'"'s layers to the alternate.
		GIT_TRACE2_EVENT="$PWD/m.tr" \
			git maintenance run --auto --task=commit-graph &&
		test_grep ! "\"git\",\"commit-graph\",\"write\"" m.tr &&
		git commit-graph write --reachable --split --ancestry \
			--no-progress 2>err &&
		test_must_be_empty err &&
		test_path_is_missing $graphdir &&
		rc_check 0 main &&
		git -C ../shared2 commit-graph write --reachable --split \
			--ancestry --no-progress &&
		rc_check 1 main &&
		# a commit of its own makes the same run write
		git config maintenance.auto false &&
		test_commit f1 &&
		GIT_TRACE2_EVENT="$PWD/m2.tr" \
			git maintenance run --auto --task=commit-graph &&
		test_grep "\"git\",\"commit-graph\",\"write\"" m2.tr
	)
'

test_expect_success 'boundary discovery delta-builds over an alternate base store' '
	git init shared3 &&
	(
		cd shared3 &&
		test_commit c1 &&
		test_commit c2 &&
		git commit-graph write --reachable --split=no-merge --ancestry --no-progress
	) &&
	git init fork3 &&
	echo "$PWD/shared3/.git/objects" >fork3/.git/objects/info/alternates &&
	main_oid=$(git -C shared3 rev-parse HEAD) &&
	git -C fork3 update-ref refs/heads/main "$main_oid" &&
	(
		cd fork3 &&
		git checkout -q main &&
		test_commit c3 &&
		# the local split append must FIND the alternate base store and
		# extend it, not full-rebuild a duplicate of shared history
		GIT_TRACE2_EVENT="$PWD/alt3.tr" git -c commitGraph.writeAncestry=true \
			commit-graph write --reachable --split=no-merge --no-progress &&
		test "$(ancestry_build_path alt3.tr)" = delta &&
		git commit-graph verify --ancestry &&
		# the READ must assemble the cross-source chain, not fall back
		rc_check 1 main
	)
'

test_expect_success PERL_TEST_HELPERS 'payload keys that do not ascend are declined, not misread' '
	git init keyorder &&
	(
		cd keyorder &&
		random_dag 1 60 &&
		git -c commitGraph.ancestryCheckpointSpacing=4 \
			commit-graph write --reachable --ancestry --no-progress &&
		ancestry_reverse_full &&
		ancestry_fixup_checksum &&
		ancestry_verify_fails "checkpoint vector malformed" &&
		for a in $(git for-each-ref --format="%(refname)" refs/rd/)
		do
			git -c commitGraph.readAncestry=false for-each-ref \
				--format="%(refname) %(ahead-behind:$a)" refs/rd/ \
				>expect &&
			GIT_TRACE2_EVENT="$PWD/keyorder.tr" git for-each-ref \
				--format="%(refname) %(ahead-behind:$a)" refs/rd/ \
				>actual &&
			test_cmp expect actual &&
			git -c commitGraph.readAncestry=false \
				merge-base --all $a HEAD >expect &&
			GIT_TRACE2_EVENT="$PWD/keyorder.tr" \
				git merge-base --all $a HEAD >actual &&
			test_cmp expect actual || return 1
		done &&
		# the store still answers what the reversed record does not touch
		test_grep "\"declined\":[1-9]" keyorder.tr &&
		test_grep "\"served\":[1-9]" keyorder.tr
	)
'

test_done
