# Helper functions for testing the commit-graph ancestry store and the
# fast paths that read it.
#
# Source after test-lib.sh. All fixtures built here are synthetic and
# self-contained: they never reference any external repository or object id.

# ancestry_write [git-args...]
#
# Write the commit-graph plus the ancestry store over all reachable commits.
ancestry_write () {
	git commit-graph write --reachable --ancestry --no-progress "$@"
}

# ancestry_write_trace <trace2-out> [git-args...]
#
# Like ancestry_write, but records trace2 events to <trace2-out> so the caller
# can assert (via ancestry_build_path) whether the incremental delta build or
# the full rebuild produced the ancestry store.
ancestry_write_trace () {
	_tr=$1 &&
	shift &&
	GIT_TRACE2_EVENT="$_tr" \
		git commit-graph write --reachable --ancestry --no-progress "$@"
}

# ancestry_build_path <trace2-event-file>  -> echoes "delta", "full", or "none"
#
# Report which build path wrote the ancestry store, from the trace2 marker.
ancestry_build_path () {
	if grep -q '"key":"delta-build"' "$1"
	then
		echo delta
	elif grep -q '"key":"full-build"' "$1"
	then
		echo full
	else
		echo none
	fi
}

# ancestry_values  -> emit "<oid> <oid> <merge bases>" for every pair of refs
# via the fast path. Delta-built stores are not byte-identical to full
# rebuilds, so compare their answers instead.
ancestry_values () {
	git for-each-ref --format='%(objectname)' >values.refs &&
	for _a in $(cat values.refs)
	do
		for _b in $(cat values.refs)
		do
			_bases=$(git merge-base --all $_a $_b | sort) &&
			echo $_a $_b $_bases || return 1
		done || return 1
	done
}

# assert_delta_matches_full [write-args...]
#
# The store in the current repo was just delta-built; require that it
# verifies down to every reconstructed vector, that it answers as a forced
# full rebuild of the same graph does, and that both serve the merge bases
# of the first ref and every ref as the walk computes them.
assert_delta_matches_full () {
	rm -f "$PWD/adf.tr" &&
	GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT=1 \
		git commit-graph verify --ancestry &&
	ancestry_values >delta.vals &&
	_base=$(head -n 1 values.refs) &&
	mb_each --served "$_base" refs/ &&
	rm -f .git/objects/info/commit-graphs/*.ancestry &&
	ancestry_write_trace "$PWD/adf.tr" "$@" &&
	test "$(ancestry_build_path "$PWD/adf.tr")" = full &&
	ancestry_values >full.vals &&
	test_cmp delta.vals full.vals &&
	mb_each --served "$_base" refs/
}

# --- ancestry store (per-layer graph-<oid>.ancestry, "CGAN") -----------------

# ancestry_graph_hash [objdir]  -> the checksum of the tip graph layer
ancestry_graph_hash () {
	_info=${1:-.git}/objects/info
	if test -f "$_info/commit-graphs/commit-graph-chain"
	then
		tail -n 1 "$_info/commit-graphs/commit-graph-chain"
	elif test -f "$_info/commit-graph"
	then
		_size=$(wc -c <"$_info/commit-graph") &&
		od -An -v -tx1 -j$(( _size - $(test_oid rawsz) )) \
			"$_info/commit-graph" | tr -d " \n"
	fi
}

# ancestry_file [objdir]  -> the store of the tip graph layer, if present
ancestry_file () {
	_store=${1:-.git}/objects/info/commit-graphs &&
	_store=$_store/graph-$(ancestry_graph_hash "$1").ancestry &&
	test -f "$_store" &&
	echo "$_store"
}

# ancestry_exists [objdir]
ancestry_exists () {
	test -n "$(ancestry_file "$1")"
}

# ancestry_verify_fails <message>
#
# commit-graph verify --ancestry fails and reports <message>.
ancestry_verify_fails () {
	test_must_fail git commit-graph verify --ancestry 2>verify.err &&
	test_grep "$1" verify.err
}

# ancestry_header [objdir]  -> sets AH_NUM AH_K AH_NFULL AH_NDELTA AH_NCK
# AH_NUM_MERGE_DELTAS from the LAYR chunk and the index chunk sizes.
ancestry_header () {
	AH_NUM=$(ancestry_layer_field 0 4 "$1") &&
	AH_K=$(ancestry_layer_field 8 4 "$1") &&
	AH_NFULL=$(( $(ancestry_chunk_size FCKI "$1") / 8 )) &&
	AH_NDELTA=$(( $(ancestry_chunk_size DCKI "$1") / 8 )) &&
	AH_NCK=$(( AH_NFULL + AH_NDELTA )) &&
	AH_NUM_MERGE_DELTAS=$(( $(ancestry_chunk_size MDLI "$1") / 8 ))
}

# ancestry_be <offset> <width> [objdir] [file]  -> echoes the big-endian
# unsigned field of <width> bytes at <offset>
ancestry_be () {
	_f=${4:-$(ancestry_file "$3")} &&
	_v=0 &&
	for _b in $(od -An -tu1 -j"$1" -N"$2" "$_f")
	do
		_v=$(( (_v << 8) + _b ))
	done &&
	echo "$_v"
}

# ancestry_chunk <id> [objdir] [file]  -> echoes "<offset> <size>" of the
# chunk with the four-character <id>, or nothing when the file has none
ancestry_chunk () {
	_cf=${3:-$(ancestry_file "$2")} &&
	_want=$(printf "%s" "$1" | od -An -tx1 | tr -d " \n") &&
	_nc=$(ancestry_be 6 1 "" "$_cf") &&
	set -- $(od -An -v -tx1 -j8 -N$(( 12 * (_nc + 1) )) "$_cf" |
		tr -s " \n" "  " |
		awk -v want="$_want" '{
			for (i = 1; i + 11 <= NF; i += 12) {
				off = ""
				for (j = 4; j < 12; j++)
					off = off $(i + j)
				if (found) {
					print start, off
					exit
				}
				if ($i $(i + 1) $(i + 2) $(i + 3) == want) {
					found = 1
					start = off
				}
			}
		}')
	test $# = 2 && echo "$(( 0x$1 )) $(( 0x$2 - 0x$1 ))"
}

# ancestry_toc_entry <id> [objdir]  -> echoes the byte offset of the chunk
# lookup entry for <id>, whose first four bytes are the chunk ID
ancestry_toc_entry () {
	_tf=$(ancestry_file "$2") &&
	_want=$(printf "%s" "$1" | od -An -tx1 | tr -d " \n") &&
	_nc=$(ancestry_be 6 1 "" "$_tf") &&
	od -An -v -tx1 -j8 -N$(( 12 * _nc )) "$_tf" |
	tr -s " \n" "  " |
	awk -v want="$_want" '{
		for (i = 1; i + 3 <= NF; i += 12)
			if ($i $(i + 1) $(i + 2) $(i + 3) == want) {
				print 8 + i - 1
				exit
			}
	}'
}

# ancestry_chunk_offset <id> [objdir] [file]
ancestry_chunk_offset () {
	set -- $(ancestry_chunk "$@") &&
	echo "$1"
}

# ancestry_chunk_size <id> [objdir] [file]  -> 0 when the chunk is absent
ancestry_chunk_size () {
	set -- $(ancestry_chunk "$@") &&
	echo "${2:-0}"
}

# ancestry_layer_field <offset> <width> [objdir] [file]  -> a field of the
# LAYR chunk after its graph oid: commits (0), base commits (4), checkpoint
# spacing (8), and the field widths (12, 13, 14)
ancestry_layer_field () {
	ancestry_be $(( $(ancestry_chunk_offset LAYR "$3" "$4") +
			$(test_oid rawsz) + $1 )) "$2" "$3" "$4"
}

# ancestry_widths [objdir]  -> sets A_PB (bits per position, walk index, or
# count), A_CB (bits per CHAIN entry), and A_CPB (bits of a chain position)
ancestry_widths () {
	A_PB=$(ancestry_layer_field 12 1 "$1") &&
	A_CB=$(ancestry_layer_field 13 1 "$1") &&
	A_CPB=$(ancestry_layer_field 14 1 "$1")
}

# ancestry_bits_get <chunk> <index> <bits> [objdir]  -> echoes field <index> of
# a column of <bits>-bit fields, packed from the high bit down
ancestry_bits_get () {
	_bo=$(( $2 * $3 )) &&
	_skip=$(( _bo % 8 )) &&
	_n=$(( (_skip + $3 + 7) / 8 )) &&
	_raw=$(ancestry_be $(( $(ancestry_chunk_offset "$1" "$4") + _bo / 8 )) \
		"$_n" "$4") &&
	echo $(( (_raw >> (8 * _n - _skip - $3)) & ((1 << $3) - 1) ))
}

# ancestry_bits_set <chunk> <index> <bits> <value> [objdir]
ancestry_bits_set () {
	_bo=$(( $2 * $3 )) &&
	_skip=$(( _bo % 8 )) &&
	_n=$(( (_skip + $3 + 7) / 8 )) &&
	_off=$(( $(ancestry_chunk_offset "$1" "$5") + _bo / 8 )) &&
	_raw=$(ancestry_be "$_off" "$_n" "$5") &&
	_shift=$(( 8 * _n - _skip - $3 )) &&
	_raw=$(( (_raw & ~(((1 << $3) - 1) << _shift)) | ($4 << _shift) )) &&
	ancestry_mutate "$_off" "$(printf "%0$(( 2 * _n ))x" "$_raw")" "$5"
}

# ancestry_graph_pos <rev>  -> the position of <rev> in a graph of a single
# layer over all refs, which orders commits by object ID
ancestry_graph_pos () {
	_oid=$(git rev-parse "$1") &&
	git rev-list --all >graph-pos.all &&
	sort graph-pos.all >graph-pos.sorted &&
	echo $(( $(grep -n "^$_oid\$" graph-pos.sorted | cut -d: -f1) - 1 ))
}

# ancestry_walk_index <pos> [objdir]  -> echoes the walk index of <pos>
#
# Single-layer test stores have base_num_commits 0, so local and global
# positions agree.
ancestry_walk_index () {
	ancestry_widths "$2" &&
	ancestry_bits_get WALK "$1" "$A_PB" "$2"
}

# ancestry_chain_get <walk index> [objdir]  -> echoes "<chain> <pos> <flags>"
#
# A CHAIN entry packs the chain ID, the chain position (A_CPB bits), and three
# walk flags, from the most significant bit down.
ancestry_chain_get () {
	ancestry_widths "$2" &&
	_raw=$(ancestry_bits_get CHAN "$1" "$A_CB" "$2") &&
	echo "$(( _raw >> (A_CPB + 3) )) $(( (_raw >> 3) & ((1 << A_CPB) - 1) )) $(( _raw & 7 ))"
}

# ancestry_chain_set <walk index> <chain> <pos> <flags> [objdir]
ancestry_chain_set () {
	ancestry_widths "$5" &&
	ancestry_bits_set CHAN "$1" "$A_CB" \
		$(( ($2 << (A_CPB + 3)) | ($3 << 3) | $4 )) "$5"
}

# ancestry_chain_entry <pos> [objdir]  -> echoes "<chain> <chain_pos>"
ancestry_chain_entry () {
	set -- $(ancestry_chain_get "$(ancestry_walk_index "$1" "$2")" "$2")
	echo "$1 $2"
}

# ancestry_mutate <offset> <hexbytes> [objdir]
#
# Overwrite bytes at <offset> in place, like corrupt_graph_and_verify in t5318.
ancestry_mutate () {
	f=$(ancestry_file "$3") &&
	chmod u+w "$f" &&
	printf "$(printf "%s" "$2" | hex2oct)" |
	dd of="$f" bs=1 seek="$1" conv=notrunc 2>/dev/null
}

# ancestry_fixup_checksum [objdir]
#
# Recompute the trailing rawsz-byte checksum over the body so a mutated store
# passes the checksum stage and control reaches verify's structural checks.
ancestry_fixup_checksum () {
	f=$(ancestry_file "$1") &&
	rawsz=$(test_oid rawsz) &&
	algo=$(git rev-parse --show-object-format) &&
	size=$(wc -c <"$f") &&
	test_copy_bytes $(( size - rawsz )) <"$f" >"$f.body" &&
	test-tool "$algo" -b <"$f.body" >"$f.ck" &&
	cat "$f.body" "$f.ck" >"$f.tmp" &&
	mv -f "$f.tmp" "$f" &&
	rm -f "$f.body" "$f.ck"
}

# ancestry_reverse_full [objdir]
#
# Re-encode the full checkpoint record with the most pairs with its pairs in
# reverse order, so that its keys wrap instead of ascending, and move the
# offsets after it. Fix the checksum with ancestry_fixup_checksum.
ancestry_reverse_full () {
	f=$(ancestry_file "$1")
	perl -e '
		my ($f) = @ARGV;
		open my $fh, "<", $f or die "open $f: $!";
		binmode $fh; local $/; my $buf = <$fh>; close $fh;
		my $be64 = sub { my ($h, $l) = unpack("NN", $_[0]); $h * 2**32 + $l };
		my $nc = ord(substr($buf, 6, 1));
		my (@toc, %start, %end);
		push @toc, [substr($buf, 8 + 12 * $_, 4),
			    $be64->(substr($buf, 12 + 12 * $_, 8))] for 0 .. $nc;
		for my $k (0 .. $nc - 1) {
			$start{$toc[$k][0]} = $toc[$k][1];
			$end{$toc[$k][0]} = $toc[$k + 1][1];
		}
		my ($i0, $i1, $d0) = ($start{FCKI}, $end{FCKI}, $start{FCKD});
		my $dec = sub {
			my ($p) = @_;
			my $c = ord(substr($buf, $$p++, 1));
			my $v = $c & 127;
			while ($c & 128) {
				$c = ord(substr($buf, $$p++, 1));
				$v = (($v + 1) << 7) + ($c & 127);
			}
			return $v;
		};
		my $enc = sub {
			my ($v) = @_;
			my @b = ($v & 127);
			while ($v >>= 7) {
				$v--;
				unshift @b, 128 | ($v & 127);
			}
			return pack("C*", @b);
		};
		# The record with the most pairs.
		my ($best, $from, $to, @pairs) = (-1);
		my $s = 0;
		for (my $e = $i0, my $idx = 0; $e < $i1; $e += 8, $idx++) {
			my $rend = unpack("N", substr($buf, $e + 4, 4));
			my $p = $d0 + $s;
			my $n = unpack("N", substr($buf, $p, 4));
			if ($n > @pairs) {
				my ($q, $prev) = ($p + 4, 0);
				@pairs = ();
				for my $j (0 .. $n - 1) {
					my $g = $dec->(\$q);
					my $v = $dec->(\$q);
					$prev = $j ? ($prev + $g + 1) % 2**32 : $g;
					push @pairs, [$prev, $v];
				}
				($best, $from, $to) = ($idx, $s, $rend);
			}
			$s = $rend;
		}
		die "no record with two pairs" if @pairs < 2;
		my ($new, $prev) = (pack("N", scalar @pairs), 0);
		my $j = 0;
		for my $pv (reverse @pairs) {
			my $g = $j++ ? ($pv->[0] - $prev - 1) % 2**32 : $pv->[0];
			$new .= $enc->($g) . $enc->($pv->[1]);
			$prev = $pv->[0];
		}
		my $delta = length($new) - ($to - $from);
		substr($buf, $d0 + $from, $to - $from) = $new;
		($i0, $i1) = ($i0 + $delta, $i1 + $delta) if $i0 > $d0;
		for (my $e = $i0 + 8 * $best; $e < $i1; $e += 8) {
			my $rend = unpack("N", substr($buf, $e + 4, 4));
			substr($buf, $e + 4, 4) = pack("N", $rend + $delta);
		}
		for my $k (0 .. $nc) {
			next unless $toc[$k][1] > $d0;
			my $off = $toc[$k][1] + $delta;
			substr($buf, 12 + 12 * $k, 8) =
				pack("NN", int($off / 2**32), $off % 2**32);
		}
		open my $out, ">", "$f.tmp" or die "open $f.tmp: $!";
		binmode $out; print $out $buf; close $out;
	' "$f" &&
	mv -f "$f.tmp" "$f"
}

# --- reads with and without the store -----------------------------------------
#
# ancestry_stat <trace2-event-file> <name>  -> echoes a counter of the
# "ancestry" "statistics" event, or 0 when the store was not consulted
ancestry_stat () {
	_v=$(sed -n "s/.*\"key\":\"statistics\",\"value\":{.*\"$2\":\([0-9]*\).*/\1/p" \
		"$1" | tail -n 1) &&
	echo "${_v:-0}"
}

# ancestry_fired <trace2-event-file>  -> the store answered a query
ancestry_fired () {
	test "$(ancestry_stat "$1" served)" -gt 0
}

# ancestry_live_fired <trace2-event-file>  -> the store answered a query
# from a live layer over commits no stored layer covers
ancestry_live_fired () {
	test "$(ancestry_stat "$1" served_live)" -gt 0
}

# ancestry_two_modes [--walk] [--kind=<kind>] <git-args>...
#
# Run git with and without commitGraph.readAncestry and require the same
# output and exit code. Also require that the store answered a query, of
# <kind> if given (count, ahead_behind, merge_base, containment), or with
# --walk that it answered none. The output is left in two-modes.actual.
ancestry_two_modes () {
	_op=-gt &&
	_kind=served &&
	if test "$1" = --walk
	then
		_op=-eq &&
		shift
	fi &&
	case "$1" in
	--kind=*)
		_kind=${1#--kind=} &&
		shift
		;;
	esac &&
	rm -f two-modes.tr &&
	_expect_code=0 &&
	{
		git -c commitGraph.readAncestry=false "$@" >two-modes.expect ||
		_expect_code=$?
	} &&
	# 1 is an answer (no merge base); anything else is a failure
	case "$_expect_code" in
	0|1) ;;
	*) return 1 ;;
	esac &&
	_actual_code=0 &&
	{
		GIT_TRACE2_EVENT="$PWD/two-modes.tr" git "$@" >two-modes.actual ||
		_actual_code=$?
	} &&
	test "$_expect_code" = "$_actual_code" &&
	test_cmp two-modes.expect two-modes.actual &&
	test "$(ancestry_stat two-modes.tr "$_kind")" $_op 0
}

# rc_check <0|1> <args...>
#
# rev-list --count <args> gives the same count with and without the store,
# which answers it exactly when the first argument is 1.
rc_check () {
	if test "$1" = 1
	then
		shift &&
		ancestry_two_modes --kind=count rev-list --count "$@"
	else
		shift &&
		ancestry_two_modes --walk --kind=count rev-list --count "$@"
	fi
}

# mb_check <0|1> <rev> [<rev2>]
#
# merge-base --all <rev> <rev2> gives the same answer with and without the
# store, which answers it exactly when the first argument is 1. Without
# <rev2>, <rev> is its own second commit, so that the store reconstructs its
# vector and resolves it as its own merge base.
mb_check () {
	if test "$1" = 1
	then
		shift &&
		ancestry_two_modes --kind=merge_base merge-base --all "$1" "${2:-$1}"
	else
		shift &&
		ancestry_two_modes --walk --kind=merge_base \
			merge-base --all "$1" "${2:-$1}"
	fi
}

# mb_each [--served | --walk | --no-compare] <base> <ref-pattern>...
#
# merge-base --all of <base> and each ref matching <ref-pattern> gives the
# same answer with and without the store. With --served, the store must
# answer at least one of them, with --walk none. With --no-compare, only
# require that the reads with the store succeed. The trace2 events of the
# reads with the store are appended to mb-each.tr.
mb_each () {
	_mode= &&
	case "$1" in
	--served|--walk|--no-compare)
		_mode=$1 &&
		shift
		;;
	esac &&
	_base=$1 &&
	shift &&
	rm -f mb-each.tr &&
	git for-each-ref --format="%(refname)" "$@" >mb-each.refs &&
	test -s mb-each.refs &&
	while read _ref
	do
		_actual_code=0 &&
		{
			GIT_TRACE2_EVENT="$PWD/mb-each.tr" \
				git merge-base --all "$_base" "$_ref" \
				>mb-each.actual || _actual_code=$?
		} &&
		case "$_actual_code" in
		0|1) ;;
		*) return 1 ;;
		esac &&
		if test "$_mode" != --no-compare
		then
			_expect_code=0 &&
			{
				git -c commitGraph.readAncestry=false \
					merge-base --all "$_base" "$_ref" \
					>mb-each.expect || _expect_code=$?
			} &&
			test "$_expect_code" = "$_actual_code" &&
			test_cmp mb-each.expect mb-each.actual
		fi || return 1
	done <mb-each.refs &&
	case "$_mode" in
	--served)
		grep "\"served\":[1-9]" mb-each.tr >/dev/null
		;;
	--walk)
		! grep "\"served\":[1-9]" mb-each.tr >/dev/null
		;;
	esac
}

# ancestry_truncate <length> [objdir]
ancestry_truncate () {
	f=$(ancestry_file "$2") &&
	test_copy_bytes "$1" <"$f" >"$f.tmp" &&
	mv -f "$f.tmp" "$f"
}

# ancestry_corrupt <chunk> <offset> <hexbytes>
#
# Overwrite bytes in a chunk of the tip store like corrupt_chunk_file, then
# refresh the checksum so that verify reaches its structural checks.
ancestry_corrupt () {
	corrupt_chunk_file "$(ancestry_file)" "$@" &&
	ancestry_fixup_checksum
}

# ancestry_shift_base <delta> [objdir]
#
# Move the tip store <delta> commits up the chain: raise its base commit count
# and the end of its last walk, so that only chain assembly can tell.
ancestry_shift_base () {
	ancestry_widths "$2" &&
	_num=$(ancestry_layer_field 0 4 "$2") &&
	_base=$(( $(ancestry_layer_field 4 4 "$2") + $1 )) &&
	ancestry_mutate $(( $(ancestry_chunk_offset LAYR "$2") +
			    $(test_oid rawsz) + 4 )) \
		"$(printf "%08x" "$_base")" "$2" &&
	_nj=$(( $(ancestry_chunk_size JUMP "$2") * 8 / (2 * A_PB) )) &&
	ancestry_bits_set JUMP $(( 2 * (_nj - 1) )) "$A_PB" \
		$(( _base + _num - 1 )) "$2" &&
	ancestry_fixup_checksum "$2"
}

# --- topology builders (shared minimal DAGs) ---------------------------
#
# Each builder creates commits for one named minimal DAG via dag_commit and
# points refs at them. Builders echo nothing; tests read the refs with
# rev-parse. Object IDs are never hard-coded.

# dag_commit <ref> [<parent>...]
#
# Points <ref> at a new commit of the index tree whose message is <ref>. Run it
# in the calling shell, not in $(...), so that test_tick keeps the dates
# increasing.
dag_commit () {
	_ref=$1; shift
	_parents=
	for _p in "$@"
	do
		_parents="$_parents -p $_p"
	done
	test_tick &&
	_tree=$(git write-tree) &&
	_oid=$(git commit-tree $_parents -m "$_ref" "$_tree") &&
	git update-ref "$_ref" "$_oid"
}

# dag_linear <ns> <n>  -> refs/<ns>/c0 .. refs/<ns>/tip ; also refs/<ns>/root
dag_linear () {
	ns=refs/$1; n=$2
	dag_commit "$ns/c0" &&
	i=1 &&
	while test $i -lt "$n"
	do
		dag_commit "$ns/c$i" "$ns/c$((i - 1))" || return 1
		i=$((i + 1))
	done &&
	git update-ref "$ns/root" "$ns/c0" &&
	git update-ref "$ns/tip" "$ns/c$((n - 1))"
}

# dag_crisscross <ns>  -> criss-cross merges m1,m2 over shared parents a,b.
#   root -> a, b ; m1 = merge(a,b) ; m2 = merge(a,b) ; t1 = child(m1); t2 = child(m2)
# merge-base(t1,t2) = {a,b}, two incomparable bases. Sets refs/<ns>/{root,a,b,m1,m2,t1,t2}.
dag_crisscross () {
	ns=refs/$1
	dag_commit "$ns/root" &&
	dag_commit "$ns/a" "$ns/root" &&
	dag_commit "$ns/b" "$ns/root" &&
	dag_commit "$ns/m1" "$ns/a" "$ns/b" &&
	dag_commit "$ns/m2" "$ns/a" "$ns/b" &&
	dag_commit "$ns/t1" "$ns/m1" &&
	dag_commit "$ns/t2" "$ns/m2"
}

# dag_octopus <ns> -> a 3-parent merge with 3 incomparable merge bases.
#   root -> a,b,c ; oa=child(a) ob=child(b) oc=child(c)
#   t1=merge(oa,ob,oc) ; t2=merge(a,b,c)  => merge-base(t1,t2) has 3 entries.
dag_octopus () {
	ns=refs/$1
	dag_commit "$ns/root" &&
	dag_commit "$ns/a" "$ns/root" &&
	dag_commit "$ns/b" "$ns/root" &&
	dag_commit "$ns/c" "$ns/root" &&
	dag_commit "$ns/t2" "$ns/a" "$ns/b" "$ns/c" &&
	dag_commit "$ns/oa" "$ns/a" &&
	dag_commit "$ns/ob" "$ns/b" &&
	dag_commit "$ns/oc" "$ns/c" &&
	dag_commit "$ns/t1" "$ns/oa" "$ns/ob" "$ns/oc"
}

# dag_disjoint <ns> -> two unrelated roots, refs/<ns>/{t1,t2}. No common ancestor.
dag_disjoint () {
	ns=refs/$1
	dag_commit "$ns/r1" &&
	dag_commit "$ns/r2" &&
	dag_commit "$ns/t1" "$ns/r1" &&
	dag_commit "$ns/t2" "$ns/r2"
}

# random_dag <seed> <ncommits>
#
# Deterministic synthetic DAG. Uses test-tool genrandom for
# reproducible parent selection, and refs every commit as refs/rd/c<i> in
# creation order so that `commit-graph write --reachable` graphs the whole
# pool. Two deterministic gadgets (a criss-cross and a double 3-way merge) are
# appended so multi-base intersections are always exercised regardless of the
# PRNG.
random_dag () {
	seed=$1; n=$2
	test-tool genrandom "$seed" "$((n * 4))" >rd-raw &&
	od -An -tu1 <rd-raw | tr -s ' ' '\n' | sed '/^$/d' >rd-bytes &&
	dag_commit refs/rd/c0 || return 1
	i=1
	byteline=1
	# Sets $b and advances, so it must not run in $(...).
	pick_byte () {
		b=$(sed -n "${byteline}p" rd-bytes)
		byteline=$((byteline + 1))
		test -n "$b" || b=0
	}
	while test $i -lt "$n"
	do
		pick_byte
		kind=$(( b % 3 ))
		pick_byte
		p1=refs/rd/c$(( b % i ))
		p2=
		if test $i -ge 2 && test $kind -eq 0
		then
			pick_byte
			p2=refs/rd/c$(( b % i ))
			test "$p1" = "$p2" && p2=
		fi
		dag_commit "refs/rd/c$i" "$p1" ${p2:+"$p2"} || return 1
		i=$((i + 1))
	done
	# --- deterministic gadgets, anchored on the root --------------------------
	dag_commit refs/rd/x refs/rd/c0 &&
	dag_commit refs/rd/y refs/rd/c0 &&
	dag_commit refs/rd/z refs/rd/c0 &&
	# criss-cross pair (m1,m2): 2 bases
	dag_commit refs/rd/m1 refs/rd/x refs/rd/y &&
	dag_commit refs/rd/m2 refs/rd/x refs/rd/y &&
	# octopus pair (t1,t2): 3 bases
	dag_commit refs/rd/t1 refs/rd/x refs/rd/y refs/rd/z &&
	dag_commit refs/rd/t2 refs/rd/x refs/rd/y refs/rd/z &&
	git update-ref HEAD refs/rd/t2
}

# --- ahead-behind equivalence (ancestry store) ----------------------------------
#
# assert_ab_equiv <base> <ref-pattern...>  -> for-each-ref %(ahead-behind:<base>)
# over the matching refs, with and without the store
assert_ab_equiv () {
	_base=$1 &&
	shift &&
	ancestry_two_modes --kind=ahead_behind for-each-ref \
		--format="%(refname) %(ahead-behind:$_base)" "$@"
}

# assert_lr_equiv <A> <B>  -> rev-list --count --left-right A...B, with and
# without the store
assert_lr_equiv () {
	ancestry_two_modes --kind=count rev-list --count --left-right "$1...$2"
}
