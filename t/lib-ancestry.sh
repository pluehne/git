# Helper functions for testing the commit-graph ancestry store.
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
# can assert (via ancestry_build_path) whether the write built a store.
ancestry_write_trace () {
	_tr=$1 &&
	shift &&
	GIT_TRACE2_EVENT="$_tr" \
		git commit-graph write --reachable --ancestry --no-progress "$@"
}

# ancestry_build_path <trace2-event-file>  -> echoes "full" or "none"
#
# Report whether a build wrote the ancestry store, from the trace2 marker.
ancestry_build_path () {
	if grep -q '"key":"full-build"' "$1"
	then
		echo full
	else
		echo none
	fi
}

# --- ancestry store (graph-<layer-oid>.ancestry, "CGAN") ---------------------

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
# Full builds write stores with base_num_commits 0, so local and global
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
# Move the store <delta> commits up, as if it were built on a store below it:
# raise its base commit count and the end of its last walk, so that only the
# base commit count tells.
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
