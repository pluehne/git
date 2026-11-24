#!/bin/sh

test_description='ancestry queries with and without the commit-graph ancestry store'
. ./perf-lib.sh

test_perf_large_repo

test_expect_success 'setup' '
	git rev-list --first-parent HEAD >first-parent &&
	near=$(sed -n 5p first-parent) &&
	far=$(sed -n 10000p first-parent) &&
	far=${far:-$(tail -n 1 first-parent)} &&
	git update-ref refs/ancestry-perf/near "${near:-HEAD}" &&
	git update-ref refs/ancestry-perf/far "$far" &&
	git for-each-ref --format="%(refname)" --sort=-committerdate \
		"refs/heads/*" "refs/tags/*" | head -n 100 >refs &&
	git commit-graph write --reachable --no-ancestry --no-progress &&
	cp -R .git/objects/info graph-only &&
	git commit-graph write --reachable --ancestry --no-progress
'

test_size 'commit-graph size' '
	cat graph-only/commit-graph graph-only/commit-graphs/* 2>/dev/null | wc -c
'

test_size 'ancestry store size' '
	cat .git/objects/info/commit-graphs/*.ancestry | wc -c
'

for mode in walk store
do
	case $mode in
	walk) reads=false ;;
	store) reads=true ;;
	esac
	export reads

	test_perf "merge-base, near ($mode)" '
		git -c commitGraph.readAncestry=$reads merge-base \
			refs/ancestry-perf/near HEAD
	'

	test_perf "merge-base, far ($mode)" '
		git -c commitGraph.readAncestry=$reads merge-base \
			refs/ancestry-perf/far HEAD
	'

	test_perf "merge-base --is-ancestor ($mode)" '
		git -c commitGraph.readAncestry=$reads merge-base --is-ancestor \
			refs/ancestry-perf/far HEAD
	'

	test_perf "rev-list --count ($mode)" '
		git -c commitGraph.readAncestry=$reads rev-list --count HEAD
	'

	test_perf "rev-list --count far..HEAD ($mode)" '
		git -c commitGraph.readAncestry=$reads rev-list --count \
			refs/ancestry-perf/far..HEAD
	'

	test_perf "rev-list --left-right --count far...HEAD ($mode)" '
		git -c commitGraph.readAncestry=$reads rev-list --left-right \
			--count refs/ancestry-perf/far...HEAD
	'

	test_perf "for-each-ref ahead-behind ($mode)" '
		git -c commitGraph.readAncestry=$reads for-each-ref \
			--format="%(ahead-behind:HEAD)" --stdin <refs
	'

	test_perf "for-each-ref --merged ($mode)" '
		git -c commitGraph.readAncestry=$reads for-each-ref \
			--merged=HEAD --stdin <refs
	'
done

test_done
