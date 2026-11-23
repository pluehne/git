#!/bin/sh

test_description='commit-graph ancestry store: turning reads and writes off and on

With commitGraph.readAncestry=false, readers behave as without a store and do
not open it. Without commitGraph.writeAncestry, only --ancestry and writes over
existing stores write one; a write with --no-ancestry writes none, expiry still
removes stale ones, and enabling writes again rebuilds the store on the next
maintenance run.'

. ./test-lib.sh
. "$TEST_DIRECTORY"/lib-ancestry.sh

# Take full control of when the commit-graph (and its ancestry store) is written.
GIT_TEST_COMMIT_GRAPH=0
GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS=0
GIT_TEST_COMMIT_GRAPH_ANCESTRY=0
export GIT_TEST_COMMIT_GRAPH GIT_TEST_COMMIT_GRAPH_CHANGED_PATHS
export GIT_TEST_COMMIT_GRAPH_ANCESTRY

# no_ancestry_datum <trace2-event-file>
#
# Succeeds iff readers did not consult the store: no "ancestry" statistics or
# declines, and no failure to open it ("open-failed").
no_ancestry_datum () {
	test_grep ! -e '"category":"ancestry"' -e '"key":"ancestry' "$1"
}

# mb_list <trace2-event-file> [<git-option>...]
#
# Print the merge bases of a fixed set of commit pairs, one git process per
# pair, appending the trace2 events of all of them to <trace2-event-file>.
mb_list () {
	_tr=$1 &&
	shift &&
	for _pair in "side refs/main/tip" "side refs/main/c1" \
		     "refs/main/tip refs/main/root" "work side"
	do
		GIT_TRACE2_EVENT="$_tr" git "$@" merge-base --all $_pair ||
		return 1
	done
}

test_expect_success 'setup: two branches over a shared base' '
	git init &&
	test_commit base0 &&
	dag_linear main 5 &&
	git checkout -q -b side refs/main/c2 &&
	test_commit s1 &&
	test_commit s2 &&
	git checkout -q -b work refs/main/tip
'

test_expect_success 'a plain write builds no store' '
	git commit-graph write --reachable --no-progress &&
	test_path_is_file .git/objects/info/commit-graph &&
	! ancestry_exists &&
	git gc --quiet &&
	! ancestry_exists
'

test_expect_success 'reads without a store fire no ancestry event' '
	mb_list "$PWD/in2.tr" >/dev/null &&
	no_ancestry_datum in2.tr
'

test_expect_success 'auto maintenance builds no store while writes are off' '
	# A missing store is "stale" only when writes are configured; with them
	# off (the default), auto maintenance must not build one.
	git maintenance run --auto --task=commit-graph &&
	! ancestry_exists
'

test_expect_success 'setup: build the store and enable reads' '
	ancestry_write &&
	ancestry_exists &&
	git config commitGraph.readAncestry true &&
	mb_list "$PWD/in4.tr" >expect.mb &&
	ancestry_fired in4.tr
'

test_expect_success 'with reads off, answers match and the store is untouched' '
	cp "$(ancestry_file)" store.before &&
	mb_list "$PWD/in5.tr" -c commitGraph.readAncestry=false >off.mb &&
	test_cmp expect.mb off.mb &&
	no_ancestry_datum in5.tr &&
	# the store was neither rewritten nor removed
	test_cmp_bin store.before "$(ancestry_file)"
'

test_expect_success 'reads use the store again once enabled' '
	mb_list "$PWD/in6.tr" >on.mb &&
	test_cmp expect.mb on.mb &&
	ancestry_fired in6.tr
'

test_expect_success PERL_TEST_HELPERS 'with reads off, a corrupt store is not opened' '
	cp "$(ancestry_file)" store.good &&
	test_when_finished "cp store.good \"$(ancestry_file)\"" &&
	# clobber the signature: any open attempt now fails and emits the
	# "open-failed" event, so the absence of that event proves
	# the kill switch short-circuits before I/O, not after
	ancestry_mutate 0 deadbeef &&
	mb_list "$PWD/in7off.tr" -c commitGraph.readAncestry=false \
		>corrupt-off.mb &&
	test_cmp expect.mb corrupt-off.mb &&
	no_ancestry_datum in7off.tr &&
	# on, the same read opens it, rejects it, and falls back -- still exact
	mb_list "$PWD/in7on.tr" >corrupt-on.mb &&
	test_cmp expect.mb corrupt-on.mb &&
	test_grep "\"key\":\"open-failed\"" in7on.tr
'

test_expect_success 'a --no-ancestry graph rewrite removes the stale store' '
	old_ancestry=$(ancestry_file) &&
	# age the store out of the same-second window the sweep spares for
	# racing writers (the previous test restored it with a fresh cp)
	test-tool chmtime =-5 "$old_ancestry" &&
	test_commit drift1 &&
	test_commit drift2 &&
	git commit-graph write --reachable --no-ancestry --no-progress &&
	test_path_is_missing "$old_ancestry" &&
	! ancestry_exists
'

test_expect_success 'with reads on and no store, answers stay exact' '
	ancestry_two_modes --walk merge-base --all side refs/main/tip
'

test_expect_success 'enabling writes rebuilds the store on the next maintenance run' '
	git -c commitGraph.writeAncestry=true \
		maintenance run --auto --task=commit-graph &&
	ancestry_exists &&
	git commit-graph verify --ancestry &&
	ancestry_two_modes --kind=merge_base merge-base --all side refs/main/tip
'

test_expect_success 'with reads off, merge-base does not use the store' '
	ancestry_two_modes --kind=merge_base merge-base --all side refs/main/tip &&
	# kill switch off: the store is not consulted
	GIT_TRACE2_EVENT="$PWD/mboff.tr" git -c commitGraph.readAncestry=false \
		merge-base --all side refs/main/tip &&
	no_ancestry_datum mboff.tr
'

test_done
