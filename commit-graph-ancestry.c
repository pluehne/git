#include "git-compat-util.h"
#include "config.h"
#include "csum-file.h"
#include "gettext.h"
#include "hash.h"
#include "hex.h"
#include "json-writer.h"
#include "commit.h"
#include "object.h"
#include "commit-graph.h"
#include "commit-graph-ancestry.h"
#include "commit-graph-ancestry-internal.h"
#include "commit-reach.h"
#include "odb.h"
#include "odb/source.h"
#include "progress.h"
#include "trace2.h"
#include "varint.h"
#include "chunk-format.h"
#include "repo-settings.h"
#include "repository.h"
#include "strbuf.h"

/*
 * The first of the n `width`-byte entries of a table, sorted by a leading
 * four-byte key, whose key is at least `key`, or n if none is.
 */
static inline uint32_t ancestry_table_find(const unsigned char *table,
					   uint32_t n, size_t width,
					   uint32_t key)
{
	uint32_t lo = 0, hi = n;

	while (lo < hi) {
		uint32_t mid = lo + (hi - lo) / 2;

		if (get_be32(table + st_mult(width, mid)) < key)
			lo = mid + 1;
		else
			hi = mid;
	}
	return lo;
}

/*
 * Open the deepest ancestry chain that assembles for g, trying its layers from
 * the tip down, and set *end_out and *oid_out, if given, to where it ends.
 */
struct commit_graph_ancestry *open_deepest_ancestry_chain(
	struct repository *r, struct commit_graph *g,
	uint32_t *end_out, struct object_id *oid_out)
{
	struct commit_graph *l;

	for (l = g; l; l = l->base_graph) {
		uint32_t end = l->num_commits_in_base + l->num_commits;
		struct commit_graph_ancestry *store =
			open_commit_graph_ancestry_chain(r, &l->oid, end, NULL);

		if (!store)
			continue;
		if (end_out)
			*end_out = end;
		if (oid_out)
			oidcpy(oid_out, &l->oid);
		return store;
	}
	return NULL;
}

struct ancestry_vec *ancestry_vec_dup(const struct ancestry_vec *src)
{
	struct ancestry_vec *v = ancestry_vec_new();

	if (src->nr) {
		DUP_ARRAY(v->key, src->key, src->nr);
		DUP_ARRAY(v->val, src->val, src->nr);
		v->nr = v->alloc = src->nr;
	}
	return v;
}

/* Sum of an ancestry vector's values: count[c] = |anc(c)|. */
static uint64_t ancestry_vec_sum(const struct ancestry_vec *v)
{
	uint64_t s = 0;

	for (uint32_t i = 0; i < v->nr; i++)
		s += v->val[i];
	return s;
}

/*
 * decode_varint() reads at most ten bytes, which the trailing checksum keeps
 * within the file; a varint that crosses the payload's end is malformed.
 */
static int ancestry_varint_read(const unsigned char **p,
				const unsigned char *end, uint32_t *out)
{
	const unsigned char *q = *p;
	uintmax_t v;

	if (q >= end)
		return -1;
	v = decode_varint(&q);
	if (q == *p || q > end || v > UINT32_MAX)
		return -1;
	*p = q;
	*out = v;
	return 0;
}

/*
 * Decode one (gap, value) pair of a payload into *key and *val, where the key
 * is prev + gap + 1, or gap for the first pair (i == 0). Returns -1 on a
 * malformed varint, and when the key wraps instead of ascending.
 */
static inline int ancestry_pair_read(const unsigned char **p,
				     const unsigned char *end,
				     uint32_t i, uint32_t prev,
				     uint32_t *key, uint32_t *val)
{
	const unsigned char *q = *p;
	uint32_t gap;

	/* Most pairs are two single-byte varints. */
	if (end - q >= 2 && !((q[0] | q[1]) & 0x80)) {
		gap = q[0];
		*val = q[1];
		*p = q + 2;
	} else if (ancestry_varint_read(p, end, &gap) ||
		   ancestry_varint_read(p, end, val)) {
		return -1;
	}
	*key = i ? prev + gap + 1 : gap;
	return i && *key <= prev ? -1 : 0;
}

/* Merge by binary search when src is this many times smaller than dst. */
#define GRAPH_ANCESTRY_SEARCH_RATIO 16

/*
 * Raise each of dst's chains to the maximum of dst and src, recording raises
 * in merge_delta, if not NULL, and *sum. Allocates only when dst grows.
 */
void ancestry_vec_max_into(struct ancestry_vec *dst,
			   const struct ancestry_vec *src,
			   struct ancestry_vec *merge_delta,
			   uint64_t *sum)
{
	uint32_t i = 0, j = 0, w, extra = 0;

	if (!src->nr)
		return;

	/* Binary-search a much smaller src into dst. */
	if ((uint64_t)src->nr * GRAPH_ANCESTRY_SEARCH_RATIO < dst->nr) {
		for (j = 0; j < src->nr; j++) {
			size_t lo = ancestry_vec_lower_bound(dst, src->key[j]);

			if (lo < dst->nr && dst->key[lo] == src->key[j]) {
				if (src->val[j] > dst->val[lo]) {
					ancestry_fold_raise(merge_delta, sum,
							    src->key[j],
							    src->val[j],
							    dst->val[lo]);
					dst->val[lo] = src->val[j];
				}
			} else {
				ancestry_fold_raise(merge_delta, sum,
						    src->key[j],
						    src->val[j], 0);
				extra++;
			}
		}
	} else {
		while (i < dst->nr && j < src->nr) {
			if (dst->key[i] < src->key[j]) {
				i++;
			} else if (dst->key[i] > src->key[j]) {
				ancestry_fold_raise(merge_delta, sum,
						    src->key[j],
						    src->val[j], 0);
				extra++;
				j++;
			} else {
				if (src->val[j] > dst->val[i]) {
					ancestry_fold_raise(merge_delta, sum,
							    src->key[j],
							    src->val[j],
							    dst->val[i]);
					dst->val[i] = src->val[j];
				}
				i++;
				j++;
			}
		}
		for (; j < src->nr; j++) {
			ancestry_fold_raise(merge_delta, sum, src->key[j],
					    src->val[j], 0);
			extra++;
		}
	}

	if (!extra)
		return;	/* no new chains: raised in place, no allocation */

	/* Grow dst and merge from the top; dst's raised entries win on ties. */
	REALLOC_ARRAY(dst->key, dst->nr + extra);
	REALLOC_ARRAY(dst->val, dst->nr + extra);
	dst->alloc = dst->nr + extra;
	i = dst->nr;
	j = src->nr;
	w = dst->nr + extra;
	while (j) {
		w--;
		if (i && dst->key[i - 1] >= src->key[j - 1]) {
			if (dst->key[i - 1] == src->key[j - 1])
				j--;
			i--;
			dst->key[w] = dst->key[i];
			dst->val[w] = dst->val[i];
		} else {
			j--;
			dst->key[w] = src->key[j];
			dst->val[w] = src->val[j];
		}
	}
	dst->nr += extra;
}

void ancestry_cache_init(struct ancestry_cache *c, uint32_t size)
{
	memset(c, 0, sizeof(*c));
	c->size = size;
}

struct ancestry_vec *ancestry_cache_get(struct ancestry_cache *c,
					uint32_t walk)
{
	if (!c || !c->slot || walk >= c->size)
		return NULL;
	return c->slot[walk];
}

/*
 * Cache v as the vector of walk index `walk`. Takes ownership of v, freeing
 * it if it cannot be stored.
 */
void ancestry_cache_put(struct ancestry_cache *c, uint32_t walk,
			struct ancestry_vec *v)
{
	if (!c || walk >= c->size) {
		ancestry_vec_unref(v);
		return;
	}
	if (!c->slot)
		CALLOC_ARRAY(c->slot, c->size);
	if (c->slot[walk]) {
		ancestry_vec_unref(v);
		return;
	}
	c->slot[walk] = v;
	ALLOC_GROW(c->cached, c->nr + 1, c->alloc);
	c->cached[c->nr++] = walk;
}

void ancestry_cache_release(struct ancestry_cache *c)
{
	if (!c)
		return;
	for (size_t i = 0; i < c->nr; i++)
		ancestry_vec_unref(c->slot[c->cached[i]]);
	free(c->slot);
	free(c->cached);
}

/*
 * Set *pos to c's position: its graph position in the stored layers, or its
 * position in a live layer. Returns 0 when no layer covers c. A parsed commit
 * not from the graph has COMMIT_NOT_FROM_GRAPH, beyond every store.
 */
int ancestry_covers(const struct commit_graph_ancestry *store,
		    struct commit *c, uint32_t *pos)
{
	*pos = commit_graph_position(c);
	if (*pos < ancestry_stored_total(store))
		return 1;
	for (; store && store->live; store = store->base_store) {
		khiter_t it = kh_get_oid_pos(store->live_pos, c->object.oid);

		if (it != kh_end(store->live_pos)) {
			*pos = store->base_num_commits +
			       kh_value(store->live_pos, it);
			return 1;
		}
	}
	return 0;
}

/* The layer owning global position `pos`, or NULL if none does. */
static const struct commit_graph_ancestry *ancestry_owner(
	const struct commit_graph_ancestry *top, uint32_t pos)
{
	const struct commit_graph_ancestry *store = top;

	if (pos >= ancestry_total(top))
		return NULL;
	while (store && pos < store->base_num_commits)
		store = store->base_store;
	return store;
}

/* The commit at global `pos`, or NULL when no layer holds it. */
static struct commit *ancestry_commit_at(struct repository *r,
					 const struct commit_graph_ancestry *top,
					 uint32_t pos)
{
	const struct commit_graph_ancestry *store = ancestry_owner(top, pos);
	struct object_id oid;

	if (!store)
		return NULL;
	if (store->live)
		return store->live_commits[pos - store->base_num_commits];
	load_oid_from_graph(r->objects->commit_graph, pos, &oid);
	return lookup_commit(r, &oid);
}

/* The global walk index of global `pos`, or NONE when out of range. */
uint32_t ancestry_walk_of(const struct commit_graph_ancestry *top,
			  uint32_t pos)
{
	const struct commit_graph_ancestry *store = ancestry_owner(top, pos);

	if (!store)
		return GRAPH_ANCESTRY_WALK_NONE;
	return ancestry_get_bits(store->walk, pos - store->base_num_commits,
				 store->pos_bits);
}

/*
 * Read the CHAIN entry at global walk index `w`: the chain ID, the chain
 * position and, unless `flags` is NULL, the walk flags. Returns the owning
 * layer, or NULL when no layer holds w.
 */
const struct commit_graph_ancestry *ancestry_walk_entry(
	const struct commit_graph_ancestry *top, uint32_t w,
	uint32_t *chain, uint32_t *cpos, uint32_t *flags)
{
	const struct commit_graph_ancestry *store = ancestry_owner(top, w);
	uint64_t e;
	unsigned bits;

	if (!store)
		return NULL;
	bits = store->chain_pos_bits;
	e = ancestry_get_bits(store->chain, w - store->base_num_commits,
			      store->chain_bits);
	*chain = e >> (bits + GRAPH_ANCESTRY_WALK_FLAG_BITS);
	*cpos = (uint32_t)(e >> GRAPH_ANCESTRY_WALK_FLAG_BITS) &
		((1u << bits) - 1);
	if (flags)
		*flags = e & ((1u << GRAPH_ANCESTRY_WALK_FLAG_BITS) - 1);
	return store;
}

/* Read the chain ID and chain position for global `pos` (0, 0 if absent). */
void ancestry_chain_at(const struct commit_graph_ancestry *top,
		       uint32_t pos, uint32_t *chain, uint32_t *cpos)
{
	if (!ancestry_walk_entry(top, ancestry_walk_of(top, pos), chain, cpos,
				 NULL))
		*chain = *cpos = 0;
}

/*
 * The walk index of the walk parent of the path end at walk index `w` in
 * layer store, or NONE for a root. Returns -1 when w is not a path end.
 */
static int ancestry_walk_jump(const struct commit_graph_ancestry *store,
			      uint32_t w, uint32_t *next)
{
	unsigned bits = store->pos_bits;
	uint32_t lo = 0, hi = store->num_jumps;

	while (lo < hi) {
		uint32_t mid = lo + (hi - lo) / 2;

		if (ancestry_get_bits(store->jumps, 2 * (uint64_t)mid, bits) < w)
			lo = mid + 1;
		else
			hi = mid;
	}
	if (lo == store->num_jumps ||
	    ancestry_get_bits(store->jumps, 2 * (uint64_t)lo, bits) != w)
		return -1;
	*next = ancestry_get_bits(store->jumps, 2 * (uint64_t)lo + 1, bits);
	if (*next == ancestry_none(bits))
		*next = GRAPH_ANCESTRY_WALK_NONE;
	return 0;
}

/*
 * The run of chain `chain` that layer `store` holds: its first chain position
 * *lo and its slots [*start, *end) in the layer's positions array. Returns 1
 * when the layer holds the chain, 0 when it does not, and -1 when the run lies
 * outside the positions array.
 */
static int ancestry_chain_run(const struct commit_graph_ancestry *store,
			      uint32_t chain, uint32_t *lo, uint32_t *start,
			      uint32_t *end)
{
	uint32_t n = store->num_extended_chains;

	if (chain >= store->base_chains &&
	    chain - store->base_chains < store->num_created_chains) {
		uint32_t i = chain - store->base_chains;

		*lo = 1;
		if (i)
			*start = ancestry_created_end(store, i - 1);
		else
			*start = n ? get_be32(ancestry_extended(store, n - 1) +
					      8) : 0;
		*end = ancestry_created_end(store, i);
	} else {
		uint32_t a = ancestry_table_find(store->extended_chains, n,
						 GRAPH_ANCESTRY_EXTENDED_WIDTH,
						 chain);

		if (a == n || get_be32(ancestry_extended(store, a)) != chain)
			return 0;
		*lo = get_be32(ancestry_extended(store, a) + 4);
		*start = a ? get_be32(ancestry_extended(store, a - 1) + 8) : 0;
		*end = get_be32(ancestry_extended(store, a) + 8);
	}
	if (*start > *end || *end > store->num_commits)
		return -1;
	return 1;
}

/*
 * The ancestor count in positions-array slot `slot` of layer `store`, or 0 if
 * out of range.
 */
static uint32_t ancestry_count_at_slot(
	const struct commit_graph_ancestry *store, uint32_t slot)
{
	uint32_t count = ancestry_get_bits(store->count, slot, store->pos_bits);

	return count <= ancestry_total(store) ? count : 0;
}

/*
 * The ancestor count of the commit at global walk index `w`, or 0 if absent
 * or out of range.
 */
static uint32_t ancestry_count_at_walk(const struct commit_graph_ancestry *top,
				       uint32_t w)
{
	const struct commit_graph_ancestry *store;
	uint32_t chain, cpos, lo, start, end;

	store = ancestry_walk_entry(top, w, &chain, &cpos, NULL);
	if (!store)
		return 0;
	if (ancestry_chain_run(store, chain, &lo, &start, &end) <= 0 ||
	    cpos < lo || cpos - lo >= end - start)
		return 0;
	return ancestry_count_at_slot(store, start + cpos - lo);
}

uint32_t ancestry_count_at(const struct commit_graph_ancestry *top,
			   uint32_t pos)
{
	return ancestry_count_at_walk(top, ancestry_walk_of(top, pos));
}

/*
 * The layer and positions-array slot holding chain position `cpos` on chain
 * `chain`, or NULL when no layer holds it.
 */
static const struct commit_graph_ancestry *ancestry_chain_slot(
	const struct commit_graph_ancestry *top, uint32_t chain, uint32_t cpos,
	uint32_t *slot)
{
	const struct commit_graph_ancestry *store;

	for (store = top; store; store = store->base_store) {
		uint32_t lo, start, end;
		int held = ancestry_chain_run(store, chain, &lo, &start, &end);

		if (held < 0)
			return NULL;
		if (!held || cpos < lo || cpos - lo >= end - start)
			continue;
		*slot = start + cpos - lo;
		return store;
	}
	return NULL;
}

/*
 * The commit position holding chain position `cpos` on chain `chain`.
 * Returns 0 and sets *pos, or -1 when no layer owns the pair.
 */
static int ancestry_chain_pos_lookup(const struct commit_graph_ancestry *top,
				     uint32_t chain, uint32_t cpos,
				     uint32_t *pos)
{
	uint32_t slot;
	const struct commit_graph_ancestry *store =
		ancestry_chain_slot(top, chain, cpos, &slot);

	if (!store)
		return -1;
	*pos = ancestry_get_bits(store->chain_positions, slot, store->pos_bits);
	return *pos < ancestry_total(top) ? 0 : -1;
}

/* Whether the last record of an index ends where its data chunk does. */
static int ancestry_index_ends(const unsigned char *index, uint32_t n,
			       size_t data_size)
{
	if (!n)
		return !data_size;
	return get_be32(index + st_mult(GRAPH_ANCESTRY_INDEX_WIDTH, n - 1) +
			4) == data_size;
}

/*
 * Find a table chunk of fixed-size entries; returns CHUNK_NOT_FOUND when it
 * is missing, and -1 when it is not a whole number of entries.
 */
static int ancestry_pair_table(struct chunkfile *cf, uint32_t id,
			       const unsigned char **p, size_t width,
			       uint32_t *nr)
{
	size_t size;
	int ret = pair_chunk(cf, id, p, &size);

	if (ret)
		return ret;
	if (size % width)
		return -1;
	*nr = size / width;
	return 0;
}

/*
 * Validate the ancestry file of graph layer `layer_oid` in data[0..size) and
 * point `store` into it. Returns -1 with *reason set when it is stale or
 * malformed.
 */
int parse_commit_graph_ancestry(struct repository *r,
				const unsigned char *data, size_t size,
				const struct object_id *layer_oid,
				struct commit_graph_ancestry *store,
				enum ancestry_open_reason *reason)
{
	size_t hashsz = r->hash_algo->rawsz;
	struct chunkfile *cf = NULL;
	const unsigned char *c;
	size_t csize;
	uint32_t spacing;

	if (size < GRAPH_ANCESTRY_HEADER_SIZE + CHUNK_TOC_ENTRY_SIZE + hashsz) {
		*reason = ANCESTRY_OPEN_TOO_SMALL;
		return -1;
	}
	if (get_be32(data) != GRAPH_ANCESTRY_SIGNATURE) {
		*reason = ANCESTRY_OPEN_SIGNATURE;
		return -1;
	}
	if (data[4] != GRAPH_ANCESTRY_VERSION) {
		*reason = ANCESTRY_OPEN_VERSION;
		return -1;
	}
	if (data[5] != oid_version(r->hash_algo)) {
		*reason = ANCESTRY_OPEN_HASH_VERSION;
		return -1;
	}
	if (data[7]) {
		*reason = ANCESTRY_OPEN_RESERVED;
		return -1;
	}
	cf = init_chunkfile(NULL);
	if (size < GRAPH_ANCESTRY_HEADER_SIZE +
		   (data[6] + 1) * CHUNK_TOC_ENTRY_SIZE + hashsz ||
	    read_table_of_contents(cf, data, size, GRAPH_ANCESTRY_HEADER_SIZE,
				   data[6], 1) ||
	    get_be64(data + GRAPH_ANCESTRY_HEADER_SIZE +
		     data[6] * CHUNK_TOC_ENTRY_SIZE + 4) != size - hashsz) {
		*reason = ANCESTRY_OPEN_CHUNK_LOOKUP;
		goto fail;
	}

	/* LAYR: graph OID, commits, base commits, spacing, field widths. */
	if (pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_LAYER, &c, &csize) ||
	    csize != hashsz + GRAPH_ANCESTRY_LAYER_WIDTH) {
		*reason = ANCESTRY_OPEN_LAYER;
		goto fail;
	}
	if (!hasheq(c, layer_oid->hash, r->hash_algo)) {
		*reason = ANCESTRY_OPEN_STALE;
		goto fail;
	}
	store->num_commits = get_be32(c + hashsz);
	store->base_num_commits = get_be32(c + hashsz + 4);
	spacing = get_be32(c + hashsz + 8);
	store->pos_bits = c[hashsz + 12];
	store->chain_bits = c[hashsz + 13];
	store->chain_pos_bits = c[hashsz + 14];
	/* The writer writes no empty layers. */
	if (!store->num_commits) {
		*reason = ANCESTRY_OPEN_LAYER;
		goto fail;
	}
	if (store->pos_bits < 4 || store->pos_bits > 32 ||
	    ancestry_none(store->pos_bits) <=
		    (uint64_t)store->base_num_commits + store->num_commits ||
	    c[hashsz + 15] ||
	    store->chain_bits > 57 ||
	    store->chain_pos_bits < 1 ||
	    store->chain_pos_bits > GRAPH_ANCESTRY_MAX_CHAIN_POS_BITS ||
	    store->chain_pos_bits + GRAPH_ANCESTRY_WALK_FLAG_BITS >=
		    store->chain_bits ||
	    store->chain_bits - store->chain_pos_bits -
		    GRAPH_ANCESTRY_WALK_FLAG_BITS > 32) {
		*reason = ANCESTRY_OPEN_WIDTHS;
		goto fail;
	}

	/* ABAS: the layer below and its ancestry file checksum, if any. */
	if (pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_BASE, &c, &csize)) {
		oidclr(&store->base_layer_oid, r->hash_algo);
		oidclr(&store->base_store_checksum, r->hash_algo);
	} else if (csize == 2 * hashsz && store->base_num_commits) {
		oidread(&store->base_layer_oid, c, r->hash_algo);
		oidread(&store->base_store_checksum, c + hashsz, r->hash_algo);
	} else {
		*reason = ANCESTRY_OPEN_BASE;
		goto fail;
	}

	*reason = ANCESTRY_OPEN_CHUNK_SIZE;
	if (pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_WALK, &store->walk, &csize) ||
	    csize != ancestry_bits_size(store->num_commits, store->pos_bits) ||
	    pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_CHAIN, &store->chain, &csize) ||
	    csize != ancestry_bits_size(store->num_commits, store->chain_bits) ||
	    pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_COUNT, &store->count, &csize) ||
	    csize != ancestry_bits_size(store->num_commits, store->pos_bits) ||
	    ancestry_pair_table(cf, GRAPH_ANCESTRY_CHUNKID_EXTENDED,
				&store->extended_chains,
				GRAPH_ANCESTRY_EXTENDED_WIDTH,
				&store->num_extended_chains) ||
	    ancestry_pair_table(cf, GRAPH_ANCESTRY_CHUNKID_CREATED,
				&store->created_chains,
				GRAPH_ANCESTRY_CREATED_WIDTH,
				&store->num_created_chains))
		goto fail;
	if (pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_JUMP, &store->jumps, &csize))
		goto fail;
	store->num_jumps = csize * 8 / (2 * store->pos_bits);
	if (csize != ancestry_bits_size(store->num_jumps, 2 * store->pos_bits))
		goto fail;
	/*
	 * A walk leaves this layer only through a Jump entry, so the last
	 * entry must be a path end with one, or it would run into the layer
	 * above.
	 */
	if (!(ancestry_get_bits(store->chain, store->num_commits - 1,
				store->chain_bits) & GRAPH_ANCESTRY_WALK_END) ||
	    !store->num_jumps ||
	    ancestry_get_bits(store->jumps,
			      2 * (uint64_t)(store->num_jumps - 1),
			      store->pos_bits) !=
		    store->base_num_commits + store->num_commits - 1) {
		*reason = ANCESTRY_OPEN_PATH_END;
		goto fail;
	}
	*reason = ANCESTRY_OPEN_CHUNK_SIZE;
	if (pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_POSITIONS,
		       &store->chain_positions, &csize) ||
	    csize != ancestry_bits_size(store->num_commits, store->pos_bits))
		goto fail;

	if (ancestry_pair_table(cf, GRAPH_ANCESTRY_CHUNKID_FULL_INDEX,
				&store->full_index, GRAPH_ANCESTRY_INDEX_WIDTH,
				&store->num_full) ||
	    pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_FULL_DATA, &store->full_data,
		       &store->full_data_size))
		goto fail;
	/* DELTA checkpoints are optional, but index and data come together. */
	if (ancestry_pair_table(cf, GRAPH_ANCESTRY_CHUNKID_DELTA_INDEX,
				&store->delta_index, GRAPH_ANCESTRY_INDEX_WIDTH,
				&store->num_delta) !=
	    pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_DELTA_DATA,
		       &store->delta_data, &store->delta_data_size))
		goto fail;
	if (ancestry_pair_table(cf, GRAPH_ANCESTRY_CHUNKID_MERGE_DELTA_INDEX,
				&store->merge_delta_index,
				GRAPH_ANCESTRY_INDEX_WIDTH,
				&store->num_merge_deltas) ||
	    pair_chunk(cf, GRAPH_ANCESTRY_CHUNKID_MERGE_DELTA_DATA,
		       &store->merge_delta_data,
		       &store->merge_delta_data_size))
		goto fail;
	if (!ancestry_index_ends(store->full_index, store->num_full,
				 store->full_data_size) ||
	    !ancestry_index_ends(store->delta_index, store->num_delta,
				 store->delta_data_size) ||
	    !ancestry_index_ends(store->merge_delta_index,
				 store->num_merge_deltas,
				 store->merge_delta_data_size))
		goto fail;
	store->num_checkpoints = store->num_full + store->num_delta;
	if (store->num_checkpoints && !spacing) {
		*reason = ANCESTRY_OPEN_LAYER;
		goto fail;
	}
	oidread(&store->checksum, data + size - hashsz, r->hash_algo);
	free_chunkfile(cf);
	return 0;

fail:
	free_chunkfile(cf);
	return -1;
}

/*
 * Open the ancestry file of graph layer `layer_oid` from the first object
 * source that has it. Returns -2 when it is missing, and -1 with *reason set
 * when it is unreadable, stale, or malformed.
 */
static int open_commit_graph_ancestry_file(struct repository *r,
					   const struct object_id *layer_oid,
					   struct commit_graph_ancestry *store,
					   enum ancestry_open_reason *reason)
{
	struct odb_source *source;
	int fd;
	struct stat st;
	size_t size;
	void *data;

	/*
	 * Like graph layers, stores can live in any object source, such as a
	 * fork network's alternate. Probe them in odb order.
	 */
	for (source = r->objects->sources; source; source = source->next) {
		char *filename = get_split_graph_filename_ext(
			source, oid_to_hex(layer_oid), "ancestry");
		int opened = open_commit_graph(filename, &fd, &st);

		free(filename);
		if (opened)
			break;
		if (errno != ENOENT) {
			*reason = ANCESTRY_OPEN_CANNOT_OPEN;
			return -1;
		}
	}
	if (!source)
		return -2;
	size = xsize_t(st.st_size);
	data = xmmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
	close(fd);
	if (parse_commit_graph_ancestry(r, data, size, layer_oid, store,
					reason)) {
		munmap(data, size);
		return -1;
	}
	store->map = data;
	store->map_size = size;
	return 0;
}

/* Free an ancestry file and every layer below it in its chain. */
void free_commit_graph_ancestry(struct commit_graph_ancestry *store)
{
	while (store) {
		struct commit_graph_ancestry *base = store->base_store;

		if (store->live) {
			free(store->map);
			free(store->live_commits);
			kh_destroy_oid_pos(store->live_pos);
		} else if (store->map) {
			munmap(store->map, store->map_size);
		}
		free(store);
		store = base;
	}
}

/*
 * Each layer's chain IDs continue after those created in the layers below.
 * A walk passes each commit and reads each merge-delta and delta checkpoint
 * record at most once, and a pair takes at least two bytes, which bounds the
 * pairs it can gather.
 */
void ancestry_set_base_chains(struct commit_graph_ancestry *store)
{
	struct commit_graph_ancestry *base = store->base_store;

	if (base)
		ancestry_set_base_chains(base);
	store->base_chains = base ?
		base->base_chains + base->num_created_chains : 0;
	store->max_pairs = (base ? base->max_pairs : 0) + store->num_commits +
			   store->merge_delta_data_size / 2 +
			   store->delta_data_size / 2;
}

/*
 * Assemble the chain of ancestry files whose top layer is keyed to tip_oid,
 * following each layer's base down to the root. The layers must partition [0,
 * expected_total) exactly. Returns NULL otherwise, so that readers fall back,
 * and sets *reason_out, if given, to why, or to ANCESTRY_OPEN_NONE when the
 * tip is missing.
 */
struct commit_graph_ancestry *open_commit_graph_ancestry_chain(
	struct repository *r, const struct object_id *tip_oid,
	uint32_t expected_total, enum ancestry_open_reason *reason_out)
{
	struct commit_graph_ancestry *top = NULL, *prev = NULL;
	struct object_id want = *tip_oid;
	uint32_t end = expected_total;
	enum ancestry_open_reason reason = ANCESTRY_OPEN_NONE;

	if (reason_out)
		*reason_out = ANCESTRY_OPEN_NONE;
	for (;;) {
		struct commit_graph_ancestry *store;
		int rc;

		CALLOC_ARRAY(store, 1);
		rc = open_commit_graph_ancestry_file(r, &want, store, &reason);
		if (rc) {
			free(store);
			/*
			 * A missing tip store is normal, so do not trace it. A
			 * missing store further down is a problem.
			 */
			if (rc == -2 && !prev)
				return NULL;
			if (rc == -2)
				reason = ANCESTRY_OPEN_MISSING_BASE;
			goto fail;
		}
		/* Link the layer in right away: one unwind path frees all. */
		if (prev)
			prev->base_store = store;
		else
			top = store;
		/* Each layer ends where prev starts, the top at expected_total. */
		if (store->base_num_commits + store->num_commits != end) {
			reason = prev ? ANCESTRY_OPEN_PARTITION : ANCESTRY_OPEN_TOTAL;
			goto fail;
		}
		/* prev must be built on this very store, not just its layer. */
		if (prev && !oideq(&prev->base_store_checksum, &store->checksum)) {
			reason = ANCESTRY_OPEN_COVER_KEY;
			goto fail;
		}
		if (!store->base_num_commits)
			break;			/* root store reached */
		want = store->base_layer_oid;
		end = store->base_num_commits;
		prev = store;
	}
	ancestry_set_base_chains(top);
	return top;

fail:
	free_commit_graph_ancestry(top);
	trace2_data_string("ancestry", r, "open-failed",
			   ancestry_open_reason_name(reason));
	if (reason_out)
		*reason_out = reason;
	return NULL;
}

/*
 * Like the Bloom filter statistics in revision.c, readers count the queries
 * they serve or decline and the work it took, and report them once at exit.
 */
static struct ancestry_statistics {
	intmax_t served, served_live, declined;
	intmax_t count, ahead_behind, merge_base, containment;
	intmax_t reconstruct_steps, reconstruct_pairs;
} ancestry_stats;
static int ancestry_stats_registered;

static void trace2_ancestry_statistics_atexit(void)
{
	struct json_writer jw = JSON_WRITER_INIT;

	jw_object_begin(&jw, 0);
	jw_object_intmax(&jw, "served", ancestry_stats.served);
	jw_object_intmax(&jw, "served_live",
			 ancestry_stats.served_live);
	jw_object_intmax(&jw, "declined", ancestry_stats.declined);
	jw_object_intmax(&jw, "count", ancestry_stats.count);
	jw_object_intmax(&jw, "ahead_behind", ancestry_stats.ahead_behind);
	jw_object_intmax(&jw, "merge_base", ancestry_stats.merge_base);
	jw_object_intmax(&jw, "containment", ancestry_stats.containment);
	jw_object_intmax(&jw, "reconstruct_steps",
			 ancestry_stats.reconstruct_steps);
	jw_object_intmax(&jw, "reconstruct_pairs",
			 ancestry_stats.reconstruct_pairs);
	jw_end(&jw);

	trace2_data_json("ancestry", NULL, "statistics", &jw);

	jw_release(&jw);
}

/* Count a query the store answered, from a live layer or not. */
static void ancestry_served(intmax_t *kind, int live)
{
	ancestry_stats.served++;
	(*kind)++;
	if (live)
		ancestry_stats.served_live++;
}

/* Count a query the store declined, and trace why. */
static void ancestry_declined(struct repository *r, const char *op,
			      const char *reason)
{
	ancestry_stats.declined++;
	trace2_data_string("ancestry", r, op, reason);
}

int commit_graph_ancestry_enabled(struct repository *r)
{
	/* Reads depend on commitGraph.readAncestry alone; check it first. */
	prepare_repo_settings(r);
	return r->settings.commit_graph_read_ancestry &&
	       generation_numbers_enabled(r);
}

/*
 * The ancestry store of the repository's commit graph, loaded once, or NULL
 * when it is absent, stale, or corrupt.
 */
static struct commit_graph_ancestry *
prepare_ancestry_store(struct repository *r)
{
	struct commit_graph *g;
	struct commit_graph_ancestry *store;

	if (!commit_graph_ancestry_enabled(r))
		return NULL;
	g = r->objects->commit_graph;

	if (trace2_is_enabled() && !ancestry_stats_registered) {
		atexit(trace2_ancestry_statistics_atexit);
		ancestry_stats_registered = 1;
	}

	if (g->ancestry)
		return g->ancestry->failed ? NULL : g->ancestry;

	/*
	 * Serve from the deepest chain that assembles, so that a missing tip
	 * store does not forfeit the layers below.
	 */
	store = open_deepest_ancestry_chain(r, g, NULL, NULL);
	if (store) {
		g->ancestry = store; /* chain top, store->failed == 0 */
		return store;
	}

	CALLOC_ARRAY(store, 1);
	store->failed = 1;
	g->ancestry = store; /* cache the failed attempt so we do not retry */
	trace2_data_string("ancestry", r,
			   "open-failed", "no-store-opened");
	return NULL;
}

/*
 * The store, with a live layer for those of `commits` that no layer covers
 * yet, unless it cannot be built. Returns NULL when there is no store.
 *
 * A live layer also covers the first `n_also` commits after `commits`, if it
 * can, as later queries in the same process may ask about them.
 */
static struct commit_graph_ancestry *ancestry_cover_also(struct repository *r,
							 struct commit **commits,
							 size_t n, size_t n_also)
{
	struct commit_graph_ancestry *store = prepare_ancestry_store(r);

	for (size_t i = 0; store && i < n; i++) {
		struct commit_graph_ancestry *live;
		uint32_t pos;

		if (repo_parse_commit(r, commits[i]))
			break;
		if (ancestry_covers(store, commits[i], &pos))
			continue;
		if (ancestry_missed(r, store, commits[i]))
			break;
		/*
		 * One live layer per process, and one attempt: stacking one per
		 * query, as a fetch checking each updated ref would, costs more
		 * per layer, and a failed attempt would fail again.
		 */
		if (store->live || store->live_failed)
			return store;
		live = n_also ? ancestry_build_live(r, store, commits,
						    n + n_also) : NULL;
		if (!live)
			live = ancestry_build_live(r, store, commits, n);
		if (!live)
			store->live_failed = 1;
		return live ? live : store;
	}
	return store;
}

static struct commit_graph_ancestry *ancestry_cover(struct repository *r,
						    struct commit **commits,
						    size_t n)
{
	return ancestry_cover_also(r, commits, n, 0);
}

/*
 * Set *count to the ancestor count of a commit. Returns -1 when the store
 * cannot answer, so that the caller falls back to a walk.
 */
int commit_graph_ancestry_count(struct repository *r, struct commit *c,
				uint32_t *count)
{
	struct commit_graph_ancestry *store = ancestry_cover(r, &c, 1);
	uint32_t pos;

	if (!store || !ancestry_covers(store, c, &pos)) {
		if (store)
			ancestry_declined(r, "count", "uncovered");
		return -1;
	}
	*count = ancestry_count_at(store, pos);
	if (!*count) {
		ancestry_declined(r, "count", "reconstruct");
		return -1;
	}
	ancestry_served(&ancestry_stats.count,
			pos >= ancestry_stored_total(store));
	return 0;
}

/* Entry `i` of an index chunk: a walk index and the end of its record. */
static inline const unsigned char *ancestry_index_entry(
	const unsigned char *index, uint32_t i)
{
	return index + st_mult(GRAPH_ANCESTRY_INDEX_WIDTH, i);
}

/*
 * Find walk index `w` in an index of `n` (walk index, end offset) entries
 * over `data_size` bytes of data, and set [*start, *stop) to its span: each
 * entry's data starts where the previous one's ends. Returns 1 when found,
 * 0 when absent, and -1 when the span lies outside the data.
 */
static inline int ancestry_entry_find(const unsigned char *index, uint32_t n,
				      size_t data_size, uint32_t w,
				      uint32_t *start, uint32_t *stop)
{
	uint32_t lo = ancestry_table_find(index, n, GRAPH_ANCESTRY_INDEX_WIDTH, w);

	if (lo == n || get_be32(ancestry_index_entry(index, lo)) != w)
		return 0;
	*start = lo ? get_be32(ancestry_index_entry(index, lo - 1) + 4) : 0;
	*stop = get_be32(ancestry_index_entry(index, lo) + 4);
	return *start <= *stop && *stop <= data_size ? 1 : -1;
}

/* Whether layer `store` has a full or delta checkpoint at walk index `w`. */
static int ancestry_has_checkpoint(const struct commit_graph_ancestry *store,
				   uint32_t w)
{
	uint32_t start, stop;

	if (ancestry_entry_find(store->full_index, store->num_full,
				store->full_data_size, w, &start, &stop) == 1)
		return 1;
	return ancestry_entry_find(store->delta_index, store->num_delta,
				   store->delta_data_size, w, &start,
				   &stop) == 1;
}

/*
 * Iterate over a vector in key order: a full checkpoint's payload, if any,
 * raised by a sorted delta, decoded as it is consumed. Exhausted inputs read as
 * the key UINT32_MAX.
 */
struct ancestry_vec_iter {
	const unsigned char *q, *end;
	uint32_t i, n, prev, key, val;
	const struct ancestry_vec *delta;
	uint32_t j, delta_key;
	unsigned bad:1;
};

static inline void ancestry_vec_iter_advance(struct ancestry_vec_iter *it)
{
	if (it->i == it->n) {
		/* A record holds exactly its count of pairs. */
		if (it->q != it->end)
			it->bad = 1;
		it->key = UINT32_MAX;
		return;
	}
	if (ancestry_pair_read(&it->q, it->end, it->i, it->prev, &it->key,
			       &it->val)) {
		it->bad = 1;
		it->n = it->i;
		it->key = UINT32_MAX;
		return;
	}
	it->prev = it->key;
	it->i++;
}

/*
 * Iterate over `delta` raised by the FULL checkpoint record [p, end), if
 * any: an entry count, then the payload.
 */
static void ancestry_vec_iter_init(struct ancestry_vec_iter *it,
				   const unsigned char *p,
				   const unsigned char *end,
				   const struct ancestry_vec *delta)
{
	memset(it, 0, sizeof(*it));
	if (p) {
		it->q = p + GRAPH_ANCESTRY_FULL_HEADER;
		it->end = end;
		it->n = get_be32(p);
	}
	it->delta = delta;
	it->delta_key = delta && delta->nr ? delta->key[0] : UINT32_MAX;
	ancestry_vec_iter_advance(it);
}

/* Returns 1 and sets *key and *val, or 0 at the end or when malformed. */
static inline int ancestry_vec_iter_next(struct ancestry_vec_iter *it,
					 uint32_t *key, uint32_t *val)
{
	if (it->key < it->delta_key) {
		*key = it->key;
		*val = it->val;
		ancestry_vec_iter_advance(it);
		return 1;
	}
	if (it->delta_key == UINT32_MAX)
		return 0;
	*key = it->delta_key;
	*val = it->delta->val[it->j];
	if (it->key == *key) {
		if (it->val > *val)
			*val = it->val;
		ancestry_vec_iter_advance(it);
	}
	it->delta_key = ++it->j < it->delta->nr ? it->delta->key[it->j]
					       : UINT32_MAX;
	return 1;
}

/*
 * Load the FULL checkpoint record [p, end), raised by the sorted vector
 * `delta` (NULL for none), into a fresh ancestry_vec, or NULL when its
 * varint payload is malformed.
 */
struct ancestry_vec *
ancestry_store_load(const unsigned char *p, const unsigned char *end,
		    const struct ancestry_vec *delta)
{
	struct ancestry_vec_iter it;
	struct ancestry_vec *v;
	uint32_t key, val;

	/* Every entry takes at least two bytes. */
	if (get_be32(p) >
	    (size_t)(end - p - GRAPH_ANCESTRY_FULL_HEADER) / 2)
		return NULL;

	ancestry_vec_iter_init(&it, p, end, delta);
	v = ancestry_vec_new();
	v->alloc = st_add(it.n, delta ? delta->nr : 0);
	if (!v->alloc && !it.bad)
		return v;
	ALLOC_ARRAY(v->key, v->alloc);
	ALLOC_ARRAY(v->val, v->alloc);
	while (ancestry_vec_iter_next(&it, &key, &val)) {
		v->key[v->nr] = key;
		v->val[v->nr++] = val;
	}
	if (it.bad) {
		ancestry_vec_unref(v);
		return NULL;
	}
	return v;
}

/* Sort pairs by key with an LSD radix sort over the bytes keys use. */
static void ancestry_sort_pairs(struct ancestry_pair *pairs, size_t npairs)
{
	struct ancestry_pair *buf, *src = pairs, *dst;
	uint32_t used = 0;

	if (npairs < 2)
		return;
	for (size_t i = 0; i < npairs; i++)
		used |= pairs[i].key;
	ALLOC_ARRAY(buf, npairs);
	dst = buf;
	for (int shift = 0; shift < 32 && (used >> shift); shift += 8) {
		size_t count[256] = { 0 }, sum = 0;

		for (size_t i = 0; i < npairs; i++)
			count[(src[i].key >> shift) & 0xff]++;
		for (int b = 0; b < 256; b++) {
			size_t c = count[b];

			count[b] = sum;
			sum += c;
		}
		for (size_t i = 0; i < npairs; i++)
			dst[count[(src[i].key >> shift) & 0xff]++] = src[i];
		SWAP(src, dst);
	}
	if (src != pairs)
		COPY_ARRAY(pairs, src, npairs);
	free(buf);
}

/*
 * Append the `n` (key, val) pairs of the payload [q, end), or all of them for
 * UINT32_MAX, to a flat buffer; returns -1 when the payload is malformed or
 * does not end with its pairs.
 */
static inline int ancestry_collect_pairs(const unsigned char *q,
					 const unsigned char *end, uint32_t n,
					 struct ancestry_pair **pairs,
					 size_t *npairs, size_t *pairs_alloc)
{
	uint32_t prev = 0, i;

	for (i = 0; i < n && q < end; i++) {
		uint32_t key, val;

		if (ancestry_pair_read(&q, end, i, prev, &key, &val))
			return -1;
		ALLOC_GROW(*pairs, *npairs + 1, *pairs_alloc);
		(*pairs)[*npairs].key = key;
		(*pairs)[*npairs].val = val;
		prev = key;
		(*npairs)++;
	}
	return q == end && (i == n || n == UINT32_MAX) ? 0 : -1;
}

/*
 * Append the merge-delta of walk index `w`, if any, to a flat (key, val)
 * buffer; returns -1 when its span or varint payload is malformed.
 */
static int
ancestry_collect_merge_delta(const struct commit_graph_ancestry *store,
			     uint32_t w, struct ancestry_pair **pairs,
			     size_t *npairs, size_t *pairs_alloc)
{
	uint32_t start, stop;
	int found = ancestry_entry_find(store->merge_delta_index,
					store->num_merge_deltas,
					store->merge_delta_data_size, w,
					&start, &stop);

	if (found <= 0)
		return found;
	return ancestry_collect_pairs(store->merge_delta_data + start,
				      store->merge_delta_data + stop,
				      UINT32_MAX, pairs, npairs, pairs_alloc);
}

/*
 * Coalesce a (chain, position) buffer, sorting it in place, into a vector of
 * per-chain maxima.
 */
struct ancestry_vec *
ancestry_vec_coalesce_pairs(struct ancestry_pair *pairs, size_t npairs)
{
	struct ancestry_vec *v = ancestry_vec_new();

	if (!npairs)
		return v;
	ancestry_sort_pairs(pairs, npairs);
	ALLOC_ARRAY(v->key, npairs);
	ALLOC_ARRAY(v->val, npairs);
	v->alloc = npairs;
	for (size_t i = 0; i < npairs; i++) {
		if (v->nr && v->key[v->nr - 1] == pairs[i].key) {
			if (pairs[i].val > v->val[v->nr - 1])
				v->val[v->nr - 1] = pairs[i].val;
		} else {
			v->key[v->nr] = pairs[i].key;
			v->val[v->nr] = pairs[i].val;
			v->nr++;
		}
	}
	return v;
}

/*
 * Gather the entries of the DELTA checkpoint at walk index `w` in layer
 * `store` and of every DELTA hop below it, which may lead into the layers
 * below, and set [*root, *root_end) to the FULL record they end at. Returns 1
 * then, 0 when `w` has no checkpoint, and -1 when malformed.
 */
static int ancestry_checkpoint_gather(const struct commit_graph_ancestry *store,
				      uint32_t w, struct ancestry_pair **pairs,
				      size_t *npairs, size_t *pairs_alloc,
				      const unsigned char **root,
				      const unsigned char **root_end,
				      uint32_t *root_w)
{
	const struct commit_graph_ancestry *s;
	uint32_t hops = 0, max_hops = 0, start, stop;
	size_t first = *npairs, max_pairs = 0;

	/* Hops and their payloads are bounded by the layers they may visit. */
	for (s = store; s; s = s->base_store) {
		max_hops += s->num_checkpoints;
		max_pairs += s->delta_data_size / 2;
	}
	s = store;
	for (;;) {
		const unsigned char *p;
		int found = ancestry_entry_find(s->delta_index, s->num_delta,
						s->delta_data_size, w,
						&start, &stop);

		if (found < 0)
			return -1;
		if (!found)
			break;
		p = s->delta_data + start;
		if (stop - start < GRAPH_ANCESTRY_DELTA_HEADER ||
		    ++hops > max_hops ||
		    *npairs - first > max_pairs ||
		    ancestry_collect_pairs(p + GRAPH_ANCESTRY_DELTA_HEADER,
					   s->delta_data + stop,
					   get_be32(p), pairs, npairs,
					   pairs_alloc))
			return -1;
		/* The predecessor is in this layer or in one below. */
		w = get_be32(p + 4);
		s = ancestry_owner(s, w);
		if (!s)
			return -1;
	}
	switch (ancestry_entry_find(s->full_index, s->num_full,
				    s->full_data_size, w, &start, &stop)) {
	case 1:
		if (stop - start < GRAPH_ANCESTRY_FULL_HEADER)
			return -1;
		*root = s->full_data + start;
		*root_end = s->full_data + stop;
		if (root_w)
			*root_w = w;
		return 1;
	case 0:
		return hops ? -1 : 0;
	default:
		return -1;
	}
}

/*
 * Materialize the checkpoint at walk index `w`. Values only grow toward newer
 * DELTA hops, so their per-chain maxima are exact. Returns NULL if malformed.
 */
static struct ancestry_vec *
ancestry_checkpoint_load(const struct commit_graph_ancestry *store,
			 uint32_t w)
{
	struct ancestry_pair *pairs = NULL;
	size_t npairs = 0, pairs_alloc = 0;
	struct ancestry_vec *v, *delta;
	const unsigned char *root, *root_end;

	if (ancestry_checkpoint_gather(store, w, &pairs, &npairs, &pairs_alloc,
				       &root, &root_end, NULL) <= 0) {
		free(pairs);
		return NULL;
	}
	delta = ancestry_vec_coalesce_pairs(pairs, npairs);
	free(pairs);
	v = ancestry_store_load(root, root_end, delta);
	ancestry_vec_unref(delta);
	return v;
}

/*
 * A reconstruction walk's result before materialization: the vector of the
 * commit is `vec`, raised by the FULL checkpoint at `checkpoint` if set.
 */
struct ancestry_walk_result {
	const unsigned char *checkpoint, *checkpoint_end;
	struct ancestry_vec *vec;
};

/*
 * Whether walk index `w` belongs to one of the parents at the graph positions
 * `parents`, or is NONE for a root.
 */
static int ancestry_parent_at_walk(const struct commit_graph_ancestry *store,
				   const uint32_t *parents, size_t nr,
				   uint32_t w)
{
	if (!nr)
		return w == GRAPH_ANCESTRY_WALK_NONE;
	if (w == GRAPH_ANCESTRY_WALK_NONE)
		return 0;
	for (size_t i = 0; i < nr; i++)
		if (ancestry_walk_of(store, parents[i]) == w)
			return 1;
	return 0;
}

/*
 * Walk walk parents from walk index w, gathering each passed commit's own
 * position and merge-delta into g, until a root, a cached vector, or a
 * checkpoint, whose delta records are gathered too. With a bound, the walk
 * also stops at the first commit that the bound reaches, as it reaches that
 * commit's ancestors as well. Returns the reason, or -1 on a malformed store.
 */
int ancestry_gather(const struct commit_graph_ancestry *store,
		    uint32_t w, struct ancestry_cache *cache,
		    kh_base_vectors_t *base_vectors,
		    const struct anchored_vec *bound,
		    struct ancestry_gather *g)
{
	uint32_t steps = 0;
	size_t before;
	int ret = -1;

	for (;;) {
		const struct commit_graph_ancestry *owner = NULL;
		uint32_t chain, cpos, flags;

		if (bound) {
			owner = ancestry_walk_entry(store, w, &chain, &cpos,
						    &flags);
			if (!owner)
				break;
			if (anchored_get(bound, chain) >= cpos) {
				ret = ANCESTRY_STOP_REACHED;
				break;
			}
		}
		g->at = w;
		/* A cached vector already includes everything below it. */
		if (base_vectors &&
		    kh_get_base_vectors(base_vectors, w) !=
		    kh_end(base_vectors)) {
			ret = ANCESTRY_STOP_BASE_VECTOR;
			break;
		}
		if (ancestry_cache_get(cache, w)) {
			ret = ANCESTRY_STOP_CACHED;
			break;
		}
		if (!owner)
			owner = ancestry_walk_entry(store, w, &chain, &cpos,
						    &flags);
		/* Cycles in walk links would gather forever. */
		if (!owner || ++steps > ancestry_total(store) ||
		    g->nr > store->max_pairs)
			break;
		if (flags & GRAPH_ANCESTRY_WALK_CHECKPOINT) {
			/* A flag without a record is malformed, too. */
			if (ancestry_checkpoint_gather(owner, w, &g->pairs,
						       &g->nr, &g->alloc,
						       &g->root, &g->root_end,
						       &g->root_w) > 0)
				ret = ANCESTRY_STOP_CHECKPOINT;
			break;
		}

		before = g->nr;
		ALLOC_GROW(g->pairs, g->nr + 1, g->alloc);
		g->pairs[g->nr].key = chain;
		g->pairs[g->nr].val = cpos;
		g->nr++;
		if ((flags & GRAPH_ANCESTRY_WALK_MERGE_DELTA) &&
		    ancestry_collect_merge_delta(owner, w, &g->pairs, &g->nr,
						 &g->alloc))
			break;
		for (size_t i = before; g->target_pos && i < g->nr; i++)
			if (g->pairs[i].key == g->target_chain &&
			    g->pairs[i].val >= g->target_pos)
				ret = ANCESTRY_STOP_FOUND;
		if (ret == ANCESTRY_STOP_FOUND)
			break;

		/* Paths are contiguous; only a path end looks up its parent. */
		if (!(flags & GRAPH_ANCESTRY_WALK_END)) {
			w++;
			continue;
		}
		if (ancestry_walk_jump(owner, w, &w))
			break;
		if (w == GRAPH_ANCESTRY_WALK_NONE) {
			ret = ANCESTRY_STOP_ROOT;
			break;
		}
	}
	ancestry_stats.reconstruct_steps += steps;
	return ret;
}

/*
 * Reconstruct the vector of the commit at walk index `w` as the maximum of
 * what the walk to a checkpoint or root gathers and that checkpoint's vector,
 * leaving a full checkpoint unloaded in *res. Returns -1 on a malformed store.
 */
static int ancestry_reconstruct_walk(const struct commit_graph_ancestry *store,
				     uint32_t w, struct ancestry_walk_result *res)
{
	struct ancestry_gather g = { 0 };

	memset(res, 0, sizeof(*res));
	switch (ancestry_gather(store, w, NULL, NULL, NULL, &g)) {
	case ANCESTRY_STOP_ROOT:
		break;
	case ANCESTRY_STOP_CHECKPOINT:
		res->checkpoint = g.root;
		res->checkpoint_end = g.root_end;
		break;
	default:
		free(g.pairs);
		return -1;
	}
	ancestry_stats.reconstruct_pairs += g.nr;
	res->vec = ancestry_vec_coalesce_pairs(g.pairs, g.nr);
	free(g.pairs);
	return 0;
}

/*
 * Visit the chains two walk results share with the lower of their positions,
 * in one pass over both.
 */
struct ancestry_min_iter {
	struct ancestry_vec_iter a, b;
	uint32_t ka, va, kb, vb;
	unsigned advance_a:1, advance_b:1;
};

static void ancestry_min_iter_init(struct ancestry_min_iter *it,
				   const struct ancestry_walk_result *a,
				   const struct ancestry_walk_result *b)
{
	ancestry_vec_iter_init(&it->a, a->checkpoint, a->checkpoint_end, a->vec);
	ancestry_vec_iter_init(&it->b, b->checkpoint, b->checkpoint_end, b->vec);
	it->advance_a = it->advance_b = 1;
}

static inline int ancestry_min_iter_next(struct ancestry_min_iter *it,
					 uint32_t *key, uint32_t *min)
{
	for (;;) {
		if (it->advance_a &&
		    !ancestry_vec_iter_next(&it->a, &it->ka, &it->va))
			return 0;
		if (it->advance_b &&
		    !ancestry_vec_iter_next(&it->b, &it->kb, &it->vb))
			return 0;
		it->advance_a = it->ka <= it->kb;
		it->advance_b = it->kb <= it->ka;
		if (it->ka == it->kb) {
			*key = it->ka;
			*min = it->va < it->vb ? it->va : it->vb;
			return 1;
		}
	}
}

/* Reconstruct and materialize the vector of `pos`. Caller frees it. */
static struct ancestry_vec *ancestry_reconstruct(
	const struct commit_graph_ancestry *store, uint32_t pos)
{
	struct ancestry_walk_result res;
	struct ancestry_vec *v;

	if (ancestry_reconstruct_walk(store, ancestry_walk_of(store, pos), &res))
		return NULL;
	v = res.vec;
	if (res.checkpoint) {
		v = ancestry_store_load(res.checkpoint, res.checkpoint_end, v);
		ancestry_vec_unref(res.vec);
		if (!v)
			return NULL;
	}
	return v;
}

struct ancestry_verify {
	struct repository *r;
	struct commit_graph *g;
	struct commit_graph_ancestry *store;
	uint32_t from, total;	/* the positions to check */
	unsigned errors;
};

__attribute__((format (printf, 2, 3)))
static void ancestry_report(struct ancestry_verify *v, const char *fmt, ...)
{
	va_list ap;

	v->errors++;
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	fprintf(stderr, "\n");
	va_end(ap);
}

/*
 * Check `nent` sorted, in-range (chain ID, position) pairs from [*q, end),
 * or pairs up to `end` if nent is UINT32_MAX, and add their positions to
 * *sum. Returns -1 when they are malformed.
 */
static int verify_ancestry_payload(struct ancestry_verify *v,
				   const struct commit_graph_ancestry *layer,
				   const unsigned char *q,
				   const unsigned char *end, uint32_t nent,
				   uint64_t *sum)
{
	/* Keys name the chains created in this layer and below. */
	uint32_t num_chains = layer->base_chains + layer->num_created_chains;
	uint32_t key, val, prev_key = 0;

	for (uint32_t j = 0; nent == UINT32_MAX ? q < end : j < nent; j++) {
		if (ancestry_pair_read(&q, end, j, prev_key, &key, &val) ||
		    key >= num_chains || val < 1 || val > v->total)
			return -1;
		prev_key = key;
		*sum += val;
	}
	return q == end ? 0 : -1;
}

/*
 * Validate one layer's merge-deltas: ascending walk indexes of flagged
 * merges in the layer, ascending end offsets, and non-empty payloads.
 */
static void verify_ancestry_merge_deltas(struct ancestry_verify *v,
					 const struct commit_graph_ancestry *store)
{
	uint32_t start = 0, prev_w = 0;

	for (uint32_t i = 0; i < store->num_merge_deltas; i++) {
		const unsigned char *e =
			ancestry_index_entry(store->merge_delta_index, i);
		uint32_t w = get_be32(e), stop = get_be32(e + 4);
		uint32_t chain, cpos, flags;
		uint64_t sum = 0;

		if (w < store->base_num_commits ||
		    w - store->base_num_commits >= store->num_commits ||
		    (i && w <= prev_w) || stop <= start ||
		    stop > store->merge_delta_data_size) {
			ancestry_report(v, _("ancestry merge-delta index invalid at entry %"PRIu32),
					i);
			return;
		}
		if (!ancestry_walk_entry(store, w, &chain, &cpos, &flags) ||
		    !(flags & GRAPH_ANCESTRY_WALK_MERGE_DELTA))
			ancestry_report(v, _("ancestry merge-delta without its flag at walk index %"PRIu32),
					w);
		if (verify_ancestry_payload(v, store,
					    store->merge_delta_data + start,
					    store->merge_delta_data + stop,
					    UINT32_MAX, &sum))
			ancestry_report(v, _("ancestry merge-delta malformed at walk index %"PRIu32),
					w);
		prev_w = w;
		start = stop;
	}
}

/*
 * Validate one layer's full or delta checkpoints: ascending walk indexes, and
 * payloads whose vectors sum to the commit's ancestor count. A delta record
 * starts with its predecessor's walk index after the entry count.
 */
static void verify_ancestry_checkpoints(struct ancestry_verify *v,
					struct commit_graph_ancestry *store,
					int delta)
{
	const unsigned char *index = delta ? store->delta_index
					   : store->full_index;
	const unsigned char *data = delta ? store->delta_data
					  : store->full_data;
	size_t data_size = delta ? store->delta_data_size
				 : store->full_data_size;
	uint32_t n = delta ? store->num_delta : store->num_full;
	uint32_t start = 0, prev_w = 0;
	uint32_t header = delta ? GRAPH_ANCESTRY_DELTA_HEADER
				: GRAPH_ANCESTRY_FULL_HEADER;

	for (uint32_t i = 0; i < n; i++) {
		const unsigned char *e = ancestry_index_entry(index, i);
		uint32_t w = get_be32(e), stop = get_be32(e + 4);
		uint64_t sum = 0;

		if (w < store->base_num_commits ||
		    w - store->base_num_commits >= store->num_commits ||
		    (i && w <= prev_w) || stop < start ||
		    stop - start < header || stop > data_size) {
			if (delta)
				ancestry_report(v, _("ancestry delta checkpoint index invalid at entry %"PRIu32),
						i);
			else
				ancestry_report(v, _("ancestry checkpoint index invalid at entry %"PRIu32),
						i);
			return;
		}
		if (verify_ancestry_payload(v, store, data + start + header,
					    data + stop,
					    get_be32(data + start), &sum)) {
			if (delta)
				ancestry_report(v, _("ancestry delta checkpoint vector malformed at walk index %"PRIu32),
						w);
			else
				ancestry_report(v, _("ancestry checkpoint vector malformed at walk index %"PRIu32),
						w);
		} else if (delta) {
			struct ancestry_vec *mv =
				ancestry_checkpoint_load(store, w);

			if (!mv) {
				ancestry_report(v, _("ancestry delta checkpoint chain broken at walk index %"PRIu32),
						w);
			} else {
				if (ancestry_vec_sum(mv) !=
				    ancestry_count_at_walk(v->store, w))
					ancestry_report(v, _("ancestry delta checkpoint sum mismatch at walk index %"PRIu32),
							w);
				ancestry_vec_unref(mv);
			}
		} else if (sum != ancestry_count_at_walk(v->store, w)) {
			ancestry_report(v, _("ancestry checkpoint sum mismatch at walk index %"PRIu32),
					w);
		}
		prev_w = w;
		start = stop;
	}
}

/*
 * Ahead and behind are the two ancestor counts minus the shared ones: on each
 * chain both ancestries are prefixes, so they share the shorter one. Returns
 * whether a live layer covers base or tip, or -1 when the store cannot
 * answer.
 */
static int ancestry_ahead_behind(struct repository *r,
				 struct commit_graph_ancestry *store,
				 struct commit *base, struct commit *tip,
				 uint32_t *ahead, uint32_t *behind)
{
	struct ancestry_walk_result res[2] = { 0 };
	struct ancestry_min_iter it;
	const char *reason = NULL;
	uint32_t pbase, ptip, key, min;
	uint64_t shared = 0, cbase, ctip;
	int ret = -1;

	if (!ancestry_covers(store, base, &pbase) ||
	    !ancestry_covers(store, tip, &ptip)) {
		reason = "uncovered";
		goto out;
	}
	if (ancestry_reconstruct_walk(store, ancestry_walk_of(store, pbase),
				      &res[0]) ||
	    ancestry_reconstruct_walk(store, ancestry_walk_of(store, ptip),
				      &res[1])) {
		reason = "reconstruct";
		goto out;
	}
	ancestry_min_iter_init(&it, &res[0], &res[1]);
	while (ancestry_min_iter_next(&it, &key, &min))
		shared += min;
	if (it.a.bad || it.b.bad) {
		reason = "reconstruct";
		goto out;
	}
	cbase = ancestry_count_at(store, pbase);
	ctip = ancestry_count_at(store, ptip);
	if (!cbase || !ctip || shared > cbase || shared > ctip) {
		reason = "reconstruct";
		goto out;
	}
	*ahead = (uint32_t)(ctip - shared);
	*behind = (uint32_t)(cbase - shared);
	ret = pbase >= ancestry_stored_total(store) ||
	      ptip >= ancestry_stored_total(store);

out:
	if (reason)
		ancestry_declined(r, "ahead-behind", reason);
	ancestry_vec_unref(res[0].vec);
	ancestry_vec_unref(res[1].vec);
	return ret;
}

int commit_graph_ancestry_count_symmetric(struct repository *r,
					  struct commit *left,
					  struct commit *right,
					  uint32_t *left_only,
					  uint32_t *right_only)
{
	struct commit *pair[] = { left, right };
	struct commit_graph_ancestry *store = ancestry_cover(r, pair, 2);
	int live;

	if (!store)
		return -1;
	live = ancestry_ahead_behind(r, store, left, right, right_only,
				     left_only);
	if (live < 0)
		return -1;
	ancestry_served(&ancestry_stats.count, live);
	return 0;
}

/*
 * Serve ahead_behind() pairs from the store, filling counts[] and served[]
 * for those it answers. Returns how many it answered.
 */
size_t commit_graph_ancestry_ahead_behind_batch(
	struct repository *r, struct commit **commits,
	struct ahead_behind_count *counts, size_t counts_nr,
	unsigned char *served)
{
	struct commit_graph_ancestry *store;
	struct commit **tips;
	size_t nserved = 0;

	/* One live layer covers every pair's uncovered commits. */
	ALLOC_ARRAY(tips, st_mult(2, counts_nr));
	for (size_t i = 0; i < counts_nr; i++) {
		tips[2 * i] = commits[counts[i].base_index];
		tips[2 * i + 1] = commits[counts[i].tip_index];
	}
	/* Without a live layer, serve the covered pairs. */
	store = ancestry_cover(r, tips, 2 * counts_nr);
	free(tips);
	if (!store)
		return 0;

	for (size_t i = 0; i < counts_nr; i++) {
		struct commit *base = commits[counts[i].base_index];
		struct commit *tip = commits[counts[i].tip_index];
		uint32_t ahead, behind;
		int live = ancestry_ahead_behind(r, store, base, tip, &ahead,
						 &behind);

		if (live < 0)
			continue;
		counts[i].ahead = ahead;
		counts[i].behind = behind;
		served[i] = 1;
		nserved++;
		ancestry_served(&ancestry_stats.ahead_behind, live);
	}
	return nserved;
}

/* Newest first by committer date, ties to the lower object ID. */
static int ancestry_merge_base_cmp(const void *va, const void *vb)
{
	const struct commit *a = *(struct commit *const *)va;
	const struct commit *b = *(struct commit *const *)vb;

	if (a->date != b->date)
		return a->date < b->date ? 1 : -1;
	return oidcmp(&a->object.oid, &b->object.oid);
}

/* A merge-base candidate: the deepest common ancestor on one shared chain. */
struct ancestry_candidate {
	uint32_t chain, pos, count;
	unsigned dropped : 1;
};

/*
 * The commit of a candidate, setting *pos to its position, or NULL with
 * *reason set.
 */
static struct commit *ancestry_candidate_commit(
	struct repository *r, const struct commit_graph_ancestry *store,
	const struct ancestry_candidate *cand, uint32_t *pos,
	const char **reason)
{
	struct commit *c;
	uint32_t chain, cpos;

	*reason = "resolve";
	if (ancestry_chain_pos_lookup(store, cand->chain, cand->pos, pos))
		return NULL;
	/* Only verify checks the Chain Positions chunk. */
	ancestry_chain_at(store, *pos, &chain, &cpos);
	if (chain != cand->chain || cpos != cand->pos)
		return NULL;
	*reason = "reconstruct";
	c = ancestry_commit_at(r, store, *pos);
	if (!c)
		return NULL;
	/*
	 * Under GIT_COMMIT_GRAPH_PARANOIA, parsing checks that the commit
	 * exists; a stale commit graph may list one that does not.
	 */
	*reason = "missing";
	if (repo_parse_commit_gently(r, c, 1))
		return NULL;
	*reason = NULL;
	return c;
}

/* Most ancestors first. */
static int ancestry_candidate_cmp(const void *va, const void *vb)
{
	const struct ancestry_candidate *a =
		*(const struct ancestry_candidate *const *)va;
	const struct ancestry_candidate *b =
		*(const struct ancestry_candidate *const *)vb;

	return (a->count < b->count) - (a->count > b->count);
}

/*
 * Drop the candidates, sorted by chain, that the merge base at pos reaches,
 * looking up each chain of its vector.
 */
static int ancestry_drop_reached(const struct commit_graph_ancestry *store,
				 uint32_t pos, struct ancestry_candidate *cand,
				 size_t ncand)
{
	struct ancestry_vec *v = ancestry_reconstruct(store, pos);
	size_t lo = 0;

	if (!v)
		return -1;
	for (uint32_t i = 0; i < v->nr && lo < ncand; i++) {
		size_t hi = ncand;

		while (lo < hi) {
			size_t mid = lo + (hi - lo) / 2;

			if (cand[mid].chain < v->key[i])
				lo = mid + 1;
			else
				hi = mid;
		}
		if (lo < ncand && cand[lo].chain == v->key[i] &&
		    v->val[i] >= cand[lo].pos)
			cand[lo].dropped = 1;
	}
	ancestry_vec_unref(v);
	return 0;
}

/*
 * All merge bases of a and b, without a walk. On each chain, the deepest
 * common ancestor sits at the lower of the two vectors' positions, and every
 * common ancestor lies below one of these candidates. The candidate with the
 * most ancestors is a merge base, so emit candidates in that order and drop
 * those an emitted one reaches. Returns -1 when the store cannot answer.
 */
int commit_graph_ancestry_merge_bases(struct repository *r, struct commit *a,
				      struct commit *b,
				      struct commit_list **out)
{
	struct commit_graph_ancestry *store;
	struct commit *pair[] = { a, b };
	struct ancestry_walk_result res[2] = { 0 };
	struct ancestry_min_iter it;
	struct ancestry_candidate best_cand = { 0 }, *cand = &best_cand;
	struct ancestry_candidate **order = NULL;
	size_t ncand, nshared = 0;
	struct commit_stack bases = COMMIT_STACK_INIT;
	size_t i;
	struct commit_list **tail = out;
	const char *reason = NULL;
	uint32_t key, min, pa, pb;
	uint64_t shared = 0;
	int ret = -1;

	*out = NULL;
	/*
	 * Virtual commits from recursive merges have null oids, which would
	 * collide in a live layer, so leave them to the walk, as missing ones.
	 */
	if (!a || !b ||
	    is_null_oid(&a->object.oid) || is_null_oid(&b->object.oid))
		return -1;
	if (repo_parse_commit(r, a) || repo_parse_commit(r, b))
		return -1;
	store = ancestry_cover(r, pair, 2);
	if (!store)
		return -1;
	if (!ancestry_covers(store, a, &pa) || !ancestry_covers(store, b, &pb)) {
		reason = "uncovered";
		goto cleanup;
	}

	if (ancestry_reconstruct_walk(store, ancestry_walk_of(store, pa),
				      &res[0]) ||
	    ancestry_reconstruct_walk(store, ancestry_walk_of(store, pb),
				      &res[1])) {
		reason = "reconstruct";
		goto cleanup;
	}

	/*
	 * One candidate per shared chain. A first pass sums their positions
	 * and finds the one with the most ancestors, so that the common case
	 * of a single merge base collects no candidates.
	 */
	ancestry_min_iter_init(&it, &res[0], &res[1]);
	while (ancestry_min_iter_next(&it, &key, &min)) {
		uint32_t slot, count;
		const struct commit_graph_ancestry *owner =
			ancestry_chain_slot(store, key, min, &slot);

		if (!owner) {
			reason = "resolve";
			goto cleanup;	/* malformed store; never guess */
		}
		count = ancestry_count_at_slot(owner, slot);
		if (!count) {
			reason = "reconstruct";
			goto cleanup;
		}
		if (!nshared++ || count > best_cand.count) {
			best_cand.chain = key;
			best_cand.pos = min;
			best_cand.count = count;
		}
		shared += min;
	}
	if (it.a.bad || it.b.bad) {
		reason = "reconstruct";
		goto cleanup;
	}
	ncand = nshared ? 1 : 0;
	if (best_cand.count != shared) {
		/* Several merge bases: collect every candidate. */
		CALLOC_ARRAY(cand, nshared);
		ncand = 0;
		ancestry_min_iter_init(&it, &res[0], &res[1]);
		while (ncand < nshared &&
		       ancestry_min_iter_next(&it, &key, &min)) {
			uint32_t slot;
			const struct commit_graph_ancestry *owner =
				ancestry_chain_slot(store, key, min, &slot);

			cand[ncand].chain = key;
			cand[ncand].pos = min;
			cand[ncand++].count =
				ancestry_count_at_slot(owner, slot);
		}
	}

	/*
	 * A candidate reaches only candidates with fewer ancestors, so those
	 * still standing in this order are the merge bases.
	 */
	ALLOC_ARRAY(order, ncand);
	for (i = 0; i < ncand; i++)
		order[i] = &cand[i];
	QSORT(order, ncand, ancestry_candidate_cmp);
	for (i = 0; i < ncand; i++) {
		struct commit *base;
		uint32_t pos;

		if (order[i]->dropped)
			continue;
		base = ancestry_candidate_commit(r, store, order[i], &pos,
						 &reason);
		if (!base)
			goto cleanup;
		commit_stack_push(&bases, base);
		order[i]->dropped = 1;
		if (order[i]->count == shared)
			break;	/* the only merge base */
		if (ancestry_drop_reached(store, pos, cand, ncand)) {
			reason = "reconstruct";
			goto cleanup;
		}
	}
	QSORT(bases.items, bases.nr, ancestry_merge_base_cmp);
	for (i = 0; i < bases.nr; i++)
		tail = commit_list_append(bases.items[i], tail);
	ret = 0;
	ancestry_served(&ancestry_stats.merge_base,
			pa >= ancestry_stored_total(store) ||
			pb >= ancestry_stored_total(store));

cleanup:
	if (reason)
		ancestry_declined(r, "merge-base", reason);
	ancestry_vec_unref(res[0].vec);
	ancestry_vec_unref(res[1].vec);
	if (cand != &best_cand)
		free(cand);
	free(order);
	commit_stack_clear(&bases);
	return ret;
}

/* Every ancestor count lies in [1, total]. */
static void verify_ancestry_counts(struct ancestry_verify *v, int flags)
{
	struct progress *progress = NULL;

	if (flags & COMMIT_GRAPH_WRITE_PROGRESS)
		progress = start_delayed_progress(
			v->r, _("Verifying ancestor counts"),
			v->total - v->from);
	for (uint32_t pos = v->from; pos < v->total; pos++) {
		uint32_t got = ancestry_count_at(v->store, pos);

		if (got < 1 || got > v->total)
			ancestry_report(v, _("ancestry ancestor count out of range at position %"PRIu32": %"PRIu32" (expected 1..%"PRIu32")"),
					pos, got, v->total);
		display_progress(progress, pos - v->from + 1);
	}
	stop_progress(&progress);
}

/* Chain IDs are dense, and each chain holds positions 1..k exactly once. */
static void verify_ancestry_chains(struct ancestry_verify *v)
{
	uint32_t *count, *max, nchains = 0;
	uint64_t *sum;

	CALLOC_ARRAY(count, v->total);
	CALLOC_ARRAY(max, v->total);
	CALLOC_ARRAY(sum, v->total);
	for (uint32_t pos = 0; pos < v->total; pos++) {
		uint32_t chain, cpos;

		ancestry_chain_at(v->store, pos, &chain, &cpos);
		if (chain >= v->total || cpos < 1) {
			ancestry_report(v, _("ancestry chain entry out of range at position %"PRIu32),
					pos);
			continue;
		}
		count[chain]++;
		if (cpos > max[chain])
			max[chain] = cpos;
		sum[chain] += cpos;
		if (chain >= nchains)
			nchains = chain + 1;
	}
	for (uint32_t chain = 0; chain < nchains; chain++) {
		if (!count[chain])
			ancestry_report(v, _("ancestry chain IDs are not dense: chain %"PRIu32" is unused"),
					chain);
		else if (count[chain] != max[chain] ||
			 sum[chain] != (uint64_t)max[chain] * (max[chain] + 1) / 2)
			ancestry_report(v, _("ancestry chain %"PRIu32" is not a contiguous partition"),
					chain);
	}
	free(count);
	free(max);
	free(sum);
}

/* Every position resolves back to itself through the Chain Positions chunk. */
static void verify_ancestry_chain_positions(struct ancestry_verify *v)
{
	for (uint32_t pos = v->from; pos < v->total; pos++) {
		uint32_t chain, cpos, back;

		ancestry_chain_at(v->store, pos, &chain, &cpos);
		if (ancestry_chain_pos_lookup(v->store, chain, cpos, &back) ||
		    back != pos)
			ancestry_report(v, _("ancestry chain positions mismatch at position %"PRIu32),
					pos);
	}
}

/*
 * The Walk chunk is a permutation within each layer, and following a
 * commit's walk entry (the next entry, or its jump at a path end) reaches a
 * parent's walk index. The flags agree with the checkpoint and merge-delta
 * indexes.
 */
static void verify_ancestry_walk(struct ancestry_verify *v)
{
	unsigned char *seen;
	uint32_t nflags[2] = { 0 }, nindexed[2] = { 0 };
	uint32_t *parents = NULL;
	size_t parents_alloc = 0;

	CALLOC_ARRAY(seen, v->total);
	for (uint32_t pos = v->from; pos < v->total; pos++) {
		const struct commit_graph_ancestry *owner =
			ancestry_owner(v->store, pos);
		uint32_t w = ancestry_walk_of(v->store, pos), chain, cpos, flags;
		uint32_t got;
		timestamp_t date, gen;
		size_t num_parents = 0;

		if (w < owner->base_num_commits ||
		    w - owner->base_num_commits >= owner->num_commits ||
		    seen[w]) {
			ancestry_report(v, _("ancestry walk index invalid at position %"PRIu32),
					pos);
			continue;
		}
		seen[w] = 1;
		/*
		 * Take the parents from the graph verified, which may be another
		 * object directory's than the one commits are parsed from.
		 */
		if (load_commit_graph_entry(v->g, pos, &date, &gen, &parents,
					    &num_parents, &parents_alloc)) {
			ancestry_report(v, _("commit-graph has malformed parents at position %"PRIu32),
					pos);
			continue;
		}
		ancestry_walk_entry(v->store, w, &chain, &cpos, &flags);
		got = w + 1;
		if (((flags & GRAPH_ANCESTRY_WALK_END) &&
		     ancestry_walk_jump(owner, w, &got)) ||
		    !ancestry_parent_at_walk(v->store, parents, num_parents, got))
			ancestry_report(v, _("ancestry walk does not reach a parent at position %"PRIu32),
					pos);
		if (flags & GRAPH_ANCESTRY_WALK_CHECKPOINT) {
			nflags[0]++;
			if (!ancestry_has_checkpoint(owner, w))
				ancestry_report(v, _("ancestry checkpoint flag without an entry at position %"PRIu32),
						pos);
		}
		if (flags & GRAPH_ANCESTRY_WALK_MERGE_DELTA) {
			nflags[1]++;
			if (num_parents < 2)
				ancestry_report(v, _("ancestry merge-delta for a non-merge at position %"PRIu32),
						pos);
		}
	}
	free(parents);
	free(seen);

	for (struct commit_graph_ancestry *layer = v->store; layer;
	     layer = layer->base_store) {
		if (layer->base_num_commits + layer->num_commits <= v->from)
			break;
		nindexed[0] += layer->num_checkpoints;
		nindexed[1] += layer->num_merge_deltas;
	}
	if (nflags[0] != nindexed[0] || nflags[1] != nindexed[1])
		ancestry_report(v, _("ancestry walk flags disagree with the checkpoint and merge-delta indexes"));
}

/*
 * The vector that the parents of `pos` and its own chain position give, which
 * a valid store holds for it, or NULL when a parent's does not reconstruct.
 */
static struct ancestry_vec *ancestry_expected_vector(struct ancestry_verify *v,
						     uint32_t pos)
{
	struct ancestry_pair own;
	struct ancestry_vec *expect;
	uint32_t *parents = NULL;
	size_t num_parents = 0, parents_alloc = 0;
	timestamp_t date, gen;

	ancestry_chain_at(v->store, pos, &own.key, &own.val);
	expect = ancestry_vec_coalesce_pairs(&own, 1);
	if (load_commit_graph_entry(v->g, pos, &date, &gen, &parents,
				    &num_parents, &parents_alloc))
		goto fail;
	for (size_t i = 0; i < num_parents; i++) {
		struct ancestry_vec *pv;

		if (parents[i] >= v->total)
			goto fail;
		pv = ancestry_reconstruct(v->store, parents[i]);
		if (!pv)
			goto fail;
		ancestry_vec_max_into(expect, pv, NULL, NULL);
		ancestry_vec_unref(pv);
	}
	free(parents);
	return expect;
fail:
	free(parents);
	ancestry_vec_unref(expect);
	return NULL;
}

static int ancestry_vec_equal(const struct ancestry_vec *a,
			      const struct ancestry_vec *b)
{
	if (a->nr != b->nr)
		return 0;
	for (uint32_t i = 0; i < a->nr; i++)
		if (a->key[i] != b->key[i] || a->val[i] != b->val[i])
			return 0;
	return 1;
}

/*
 * The deep check, which is opt-in: every commit's reconstructed vector sums
 * to its ancestor count, and is the elementwise maximum of its parents'
 * vectors and its own chain position. With the chain order checked, too,
 * that catches payloads whose keys moved to other chains.
 */
static void verify_ancestry_reconstruct(struct ancestry_verify *v)
{
	for (uint32_t pos = v->from; pos < v->total; pos++) {
		struct ancestry_vec *vec =
			ancestry_reconstruct(v->store, pos);
		struct ancestry_vec *expect;

		if (!vec) {
			ancestry_report(v, _("ancestry reconstruct failed at position %"PRIu32),
					pos);
			continue;
		}
		if (ancestry_vec_sum(vec) != ancestry_count_at(v->store, pos))
			ancestry_report(v, _("ancestry reconstruct sum mismatch at position %"PRIu32),
					pos);
		expect = ancestry_expected_vector(v, pos);
		if (!expect || !ancestry_vec_equal(vec, expect))
			ancestry_report(v, _("ancestry vector disagrees with the parents at position %"PRIu32),
					pos);
		ancestry_vec_unref(expect);
		ancestry_vec_unref(vec);
	}
}

/*
 * Whether graph position `from` reaches `to`, by a walk over the commit
 * graph's parents bounded by to's generation; it does not consult the store.
 */
static int ancestry_graph_reaches(struct commit_graph *g, uint32_t from,
				  uint32_t to, unsigned char *seen,
				  uint32_t total)
{
	uint32_t *stack = NULL, *parents = NULL;
	size_t nr = 0, alloc = 0, num_parents, parents_alloc = 0;
	uint32_t *touched = NULL;
	size_t num_touched = 0, touched_alloc = 0;
	timestamp_t date, to_gen, gen;
	int found = 0;

	load_commit_graph_entry(g, to, &date, &to_gen, NULL, NULL, NULL);
	ALLOC_GROW(stack, nr + 1, alloc);
	stack[nr++] = from;
	while (nr && !found) {
		uint32_t cur = stack[--nr];

		num_parents = 0;
		if (load_commit_graph_entry(g, cur, &date, &gen, &parents,
					    &num_parents, &parents_alloc))
			break;
		for (size_t j = 0; j < num_parents; j++) {
			uint32_t p = parents[j];

			if (p == to) {
				found = 1;
				break;
			}
			if (p >= total || seen[p])
				continue;
			load_commit_graph_entry(g, p, &date, &gen, NULL, NULL,
						NULL);
			if (gen <= to_gen)
				continue;
			seen[p] = 1;
			ALLOC_GROW(touched, num_touched + 1, touched_alloc);
			touched[num_touched++] = p;
			ALLOC_GROW(stack, nr + 1, alloc);
			stack[nr++] = p;
		}
	}
	for (size_t j = 0; j < num_touched; j++)
		seen[touched[j]] = 0;
	free(touched);
	free(stack);
	free(parents);
	return found;
}

/*
 * Part of the deep check: each commit's predecessor on its chain is its
 * ancestor, by a walk over the commit graph that does not consult the store.
 */
static void verify_ancestry_chain_order(struct ancestry_verify *v)
{
	unsigned char *seen;

	CALLOC_ARRAY(seen, v->total);
	for (uint32_t pos = v->from; pos < v->total; pos++) {
		uint32_t chain, cpos, prev;

		ancestry_chain_at(v->store, pos, &chain, &cpos);
		if (cpos < 2)
			continue;
		if (ancestry_chain_pos_lookup(v->store, chain, cpos - 1, &prev))
			ancestry_report(v, _("ancestry chain predecessor missing at position %"PRIu32),
					pos);
		else if (!ancestry_graph_reaches(v->g, pos, prev, seen,
						 v->total))
			ancestry_report(v, _("ancestry chain predecessor is not an ancestor at position %"PRIu32),
					pos);
	}
	free(seen);
}

static const struct {
	const char *name, *message;
} ancestry_open_reasons[] = {
	[ANCESTRY_OPEN_NONE] = { NULL, N_("ancestry store is missing") },
	[ANCESTRY_OPEN_CANNOT_OPEN] = { "open",
		N_("ancestry store cannot be opened") },
	[ANCESTRY_OPEN_TOO_SMALL] = { "too-small",
		N_("ancestry store is truncated") },
	[ANCESTRY_OPEN_SIGNATURE] = { "signature",
		N_("ancestry store has a bad signature") },
	[ANCESTRY_OPEN_VERSION] = { "version",
		N_("ancestry store has an unsupported version") },
	[ANCESTRY_OPEN_HASH_VERSION] = { "hash-version",
		N_("ancestry store uses a different hash algorithm") },
	[ANCESTRY_OPEN_RESERVED] = { "reserved",
		N_("ancestry store has a non-zero reserved byte") },
	[ANCESTRY_OPEN_CHUNK_LOOKUP] = { "chunk-lookup",
		N_("ancestry store has a malformed chunk table") },
	[ANCESTRY_OPEN_LAYER] = { "layer",
		N_("ancestry store has a malformed layer chunk") },
	[ANCESTRY_OPEN_STALE] = { "stale",
		N_("ancestry store belongs to a different commit-graph layer") },
	[ANCESTRY_OPEN_WIDTHS] = { "widths",
		N_("ancestry store has invalid field widths") },
	[ANCESTRY_OPEN_BASE] = { "base",
		N_("ancestry store has a malformed base chunk") },
	[ANCESTRY_OPEN_CHUNK_SIZE] = { "chunk-size",
		N_("ancestry store has a chunk of the wrong size") },
	[ANCESTRY_OPEN_PATH_END] = { "path-end",
		N_("ancestry store does not end its walk at a path end") },
	[ANCESTRY_OPEN_MISSING_BASE] = { "missing-base",
		N_("ancestry store is missing for a lower commit-graph layer") },
	[ANCESTRY_OPEN_PARTITION] = { "partition",
		N_("ancestry stores overlap or leave a gap between them") },
	[ANCESTRY_OPEN_COVER_KEY] = { "cover-key",
		N_("ancestry store was built on a different store below it") },
	[ANCESTRY_OPEN_TOTAL] = { "total",
		N_("ancestry store does not cover the whole commit-graph") },
};

const char *ancestry_open_reason_name(enum ancestry_open_reason reason)
{
	return ancestry_open_reasons[reason].name;
}

int verify_commit_graph_ancestry(struct repository *r, struct commit_graph *g,
				 int flags)
{
	struct ancestry_verify v = { .r = r, .g = g };
	struct commit_graph_ancestry *layer;
	struct commit_graph *l;
	const struct object_id *layer_oid;
	enum ancestry_open_reason reason = ANCESTRY_OPEN_NONE;
	uint32_t total;

	/*
	 * Top layers written without a store leave the stores below them to
	 * readers, so verify those, also below top layers without corrected
	 * commit dates, which readers do not need. A store that does not open
	 * is an error, even though readers fall back past it.
	 */
	total = g->num_commits + g->num_commits_in_base;
	for (l = g; l; l = l->base_graph) {
		v.total = l->num_commits + l->num_commits_in_base;
		v.store = open_commit_graph_ancestry_chain(r, &l->oid, v.total,
							   &reason);
		if (v.store || reason)
			break;
	}
	if (!v.store) {
		if (!reason && !g->read_generation_data)
			error(_("the ancestry store requires corrected commit dates, "
				"set commitGraph.generationVersion to 2 and rewrite "
				"the commit-graph"));
		else
			error("%s", _(ancestry_open_reasons[reason].message));
		return 1;
	}
	if (v.total < total)
		warning(_("the ancestry store covers %"PRIu32" of %"PRIu32" commits"),
			v.total, total);
	/* Like the commit graph, --shallow checks only the tip layer. */
	if (flags & COMMIT_GRAPH_VERIFY_SHALLOW)
		v.from = v.store->base_num_commits;

	/* Each layer's file is keyed to the graph layer the one above names. */
	layer_oid = &l->oid;
	for (layer = v.store; layer; layer = layer->base_store) {
		if (!hashfile_checksum_valid(r->hash_algo, layer->map,
					     layer->map_size)) {
			error(_("the ancestry file for commit-graph layer %s has "
				"an incorrect checksum and is likely corrupt"),
			      oid_to_hex(layer_oid));
			free_commit_graph_ancestry(v.store);
			return 1;
		}
		if (flags & COMMIT_GRAPH_VERIFY_SHALLOW)
			break;
		layer_oid = &layer->base_layer_oid;
	}

	/* Chain assembly validated the structure, so check the values. */
	verify_ancestry_counts(&v, flags);
	verify_ancestry_chains(&v);
	verify_ancestry_chain_positions(&v);
	verify_ancestry_walk(&v);
	for (layer = v.store; layer; layer = layer->base_store) {
		if (layer->base_num_commits + layer->num_commits <= v.from)
			break;
		verify_ancestry_checkpoints(&v, layer, 0);
		verify_ancestry_checkpoints(&v, layer, 1);
		verify_ancestry_merge_deltas(&v, layer);
	}
	if (git_env_bool("GIT_TEST_COMMIT_GRAPH_ANCESTRY_RECONSTRUCT", 0)) {
		verify_ancestry_reconstruct(&v);
		verify_ancestry_chain_order(&v);
	}

	free_commit_graph_ancestry(v.store);
	return v.errors ? 1 : 0;
}

/*
 * Whether the covered commit at pos reaches chain position `cpos` on `chain`.
 * Every entry a walk gathers bounds the vector from below, so the walk stops
 * at the first that reaches it, and else reads one chain of the checkpoint.
 */
static int ancestry_reaches(const struct commit_graph_ancestry *store,
			    uint32_t pos, uint32_t chain, uint32_t cpos)
{
	struct ancestry_gather g = { .target_chain = chain, .target_pos = cpos };
	struct ancestry_vec_iter it;
	uint32_t key, val;
	int ret;

	ret = ancestry_gather(store, ancestry_walk_of(store, pos), NULL, NULL,
			      NULL, &g);
	if (ret == ANCESTRY_STOP_ROOT || ret == ANCESTRY_STOP_CHECKPOINT) {
		ret = 0;
		for (size_t i = 0; i < g.nr; i++)
			if (g.pairs[i].key == chain && g.pairs[i].val >= cpos)
				ret = 1;
		/* Read on past the chain, as readers of the whole vector do. */
		ancestry_vec_iter_init(&it, g.root, g.root_end, NULL);
		while (!ret && ancestry_vec_iter_next(&it, &key, &val))
			ret = key == chain && val >= cpos;
		if (it.bad)
			ret = -1;
	} else {
		ret = ret == ANCESTRY_STOP_FOUND ? 1 : -1;
	}
	free(g.pairs);
	return ret;
}

/*
 * Whether c lies in a stored layer though ancestry_covers() missed it, as
 * when it was parsed before the commit graph was loaded. Readers decline
 * then rather than take it for unreachable or build it into a live layer.
 */
int ancestry_missed(struct repository *r,
		    const struct commit_graph_ancestry *store,
		    struct commit *c)
{
	uint32_t pos;

	return repo_find_commit_pos_in_graph(r, c, &pos) &&
	       pos < ancestry_stored_total(store);
}

int commit_graph_ancestry_reaches(struct repository *r,
				  struct commit **tips, size_t n,
				  struct commit *c)
{
	struct commit_graph_ancestry *store;
	uint32_t pos, chain = 0, cpos = 0;
	const char *reason = NULL;
	int covered, ret = 0;

	if (is_null_oid(&c->object.oid) || repo_parse_commit(r, c))
		return -1;
	/* One live layer for all tips, if they need one. */
	store = ancestry_cover(r, tips, n);
	if (!store)
		return -1;
	covered = ancestry_covers(store, c, &pos);
	if (covered)
		ancestry_chain_at(store, pos, &chain, &cpos);
	else if (ancestry_missed(r, store, c)) {
		reason = "uncovered";
		ret = -1;
		goto out;
	}

	/* Tip by tip, to stop at the first one that reaches c. */
	for (size_t i = 0; i < n; i++) {
		uint32_t tip_pos;
		int reached;

		if (!ancestry_covers(store, tips[i], &tip_pos)) {
			reason = "uncovered";
			reached = -1;
		} else if (!covered) {
			/* The live layer covers every commit the tips reach. */
			reached = 0;
		} else {
			reached = cpos ? ancestry_reaches(store, tip_pos, chain,
							  cpos) : -1;
			if (reached < 0 && !reason)
				reason = "reconstruct";
		}
		if (reached > 0) {
			ret = 1;
			break;
		}
		if (reached < 0)
			ret = -1;
	}
out:
	if (ret < 0)
		ancestry_declined(r, "containment", reason);
	else
		ancestry_served(&ancestry_stats.containment, store->live);
	return ret;
}

/*
 * Membership probes against the union of several tips' ancestries, the
 * per-chain maximum of their vectors. A live layer covers every commit the
 * tips reach, so a commit that the store does not cover is not among them.
 */

struct ancestry_probe {
	struct repository *r;
	struct commit_graph_ancestry *store;
	struct ancestry_vec *cone;
};

void ancestry_probe_free(struct ancestry_probe *probe)
{
	if (!probe)
		return;
	ancestry_vec_unref(probe->cone);
	free(probe);
}

struct ancestry_probe_tip {
	uint32_t pos, count;
};

static int ancestry_probe_tip_cmp(const void *va, const void *vb)
{
	const struct ancestry_probe_tip *a = va, *b = vb;

	return a->count < b->count ? 1 : a->count > b->count ? -1 : 0;
}

/*
 * Raise the cone by each pair, collecting the pairs on chains it does not
 * have yet in `fresh`, so that inserting them costs one merge, not one move
 * of the cone each.
 */
static void ancestry_probe_raise(struct ancestry_vec *cone,
				 const struct ancestry_pair *pairs, size_t nr,
				 struct ancestry_pair **fresh, size_t *fresh_nr,
				 size_t *fresh_alloc)
{
	for (size_t i = 0; i < nr; i++) {
		size_t lo = ancestry_vec_lower_bound(cone, pairs[i].key);

		if (lo < cone->nr && cone->key[lo] == pairs[i].key) {
			if (pairs[i].val > cone->val[lo])
				cone->val[lo] = pairs[i].val;
			continue;
		}
		ALLOC_GROW(*fresh, *fresh_nr + 1, *fresh_alloc);
		(*fresh)[(*fresh_nr)++] = pairs[i];
	}
}

static void ancestry_probe_merge_fresh(struct ancestry_vec *cone,
				       struct ancestry_pair *fresh,
				       size_t *fresh_nr)
{
	struct ancestry_vec *v;

	if (!*fresh_nr)
		return;
	v = ancestry_vec_coalesce_pairs(fresh, *fresh_nr);
	ancestry_vec_max_into(cone, v, NULL, NULL);
	ancestry_vec_unref(v);
	*fresh_nr = 0;
}

/*
 * Fold the tips into the probe's cone, those with the most ancestors first.
 * A tip's walk stops at the first commit the cone already reaches, as the
 * cone reaches that commit's ancestors, too; only the positions and
 * merge-deltas above it are new. So each commit is walked at most once,
 * and a tip that the cone reaches costs one lookup.
 */
static int ancestry_probe_fold(struct ancestry_probe *probe,
			       struct commit_list *tips, size_t n,
			       const char **reason)
{
	struct commit_graph_ancestry *store = probe->store;
	struct ancestry_vec *cone = probe->cone;
	struct anchored_vec bound = { .anchor = cone };
	struct ancestry_probe_tip *t;
	struct ancestry_pair *fresh = NULL;
	size_t fresh_nr = 0, fresh_alloc = 0, i = 0;
	int ret = -1;

	ALLOC_ARRAY(t, n);
	for (; tips; tips = tips->next, i++) {
		if (!ancestry_covers(store, tips->item, &t[i].pos)) {
			*reason = "uncovered";
			goto out;
		}
		t[i].count = ancestry_count_at(store, t[i].pos);
	}
	QSORT(t, n, ancestry_probe_tip_cmp);

	for (i = 0; i < n; i++) {
		struct ancestry_gather g = { 0 };
		uint32_t chain, cpos;
		int stop;

		ancestry_chain_at(store, t[i].pos, &chain, &cpos);
		if (!cpos) {
			*reason = "reconstruct";
			goto out;
		}
		if (ancestry_vec_get(cone, chain) >= cpos)
			continue;
		/* Chains not merged in yet only make this walk longer. */
		if (fresh_nr > cone->nr / 4 + 64)
			ancestry_probe_merge_fresh(cone, fresh, &fresh_nr);
		stop = ancestry_gather(store, ancestry_walk_of(store, t[i].pos),
				       NULL, NULL, &bound, &g);
		if (stop == ANCESTRY_STOP_CHECKPOINT) {
			struct ancestry_vec *v =
				ancestry_store_load(g.root, g.root_end, NULL);

			if (!v) {
				free(g.pairs);
				*reason = "reconstruct";
				goto out;
			}
			ancestry_probe_merge_fresh(cone, fresh, &fresh_nr);
			ancestry_vec_max_into(cone, v, NULL, NULL);
			ancestry_vec_unref(v);
		} else if (stop != ANCESTRY_STOP_REACHED &&
			   stop != ANCESTRY_STOP_ROOT) {
			free(g.pairs);
			*reason = "reconstruct";
			goto out;
		}
		ancestry_stats.reconstruct_pairs += g.nr;
		ancestry_probe_raise(cone, g.pairs, g.nr, &fresh, &fresh_nr,
				     &fresh_alloc);
		free(g.pairs);
	}
	ancestry_probe_merge_fresh(cone, fresh, &fresh_nr);
	ret = 0;
out:
	free(fresh);
	free(t);
	return ret;
}

struct ancestry_probe *ancestry_probe_new(struct repository *r,
					  struct commit_list *tips,
					  struct commit_list *also)
{
	struct commit_graph_ancestry *store;
	struct ancestry_probe *probe;
	struct commit_list *p;
	struct commit **arr;
	size_t n = commit_list_count(tips), n_also = commit_list_count(also);
	size_t i = 0;
	const char *reason = "fold";

	if (!tips)
		return NULL;
	ALLOC_ARRAY(arr, st_add(n, n_also));
	for (p = tips; p; p = p->next)
		arr[i++] = p->item;
	for (p = also; p; p = p->next)
		arr[i++] = p->item;
	store = ancestry_cover_also(r, arr, n, n_also);
	free(arr);
	if (!store)
		return NULL;

	CALLOC_ARRAY(probe, 1);
	probe->r = r;
	probe->store = store;
	probe->cone = ancestry_vec_new();
	if (ancestry_probe_fold(probe, tips, n, &reason))
		goto fail;
	ancestry_served(&ancestry_stats.containment, store->live);
	return probe;

fail:
	ancestry_declined(r, "containment", reason);
	ancestry_probe_free(probe);
	return NULL;
}

int ancestry_probe_contains(struct ancestry_probe *probe, struct commit *c)
{
	uint32_t pos, chain, cpos;

	if (is_null_oid(&c->object.oid) || repo_parse_commit(probe->r, c))
		return 0;
	if (!ancestry_covers(probe->store, c, &pos)) {
		if (!ancestry_missed(probe->r, probe->store, c))
			return 0;
		ancestry_declined(probe->r, "containment", "uncovered");
		return -1;
	}
	ancestry_chain_at(probe->store, pos, &chain, &cpos);
	if (!cpos) {
		ancestry_declined(probe->r, "containment", "reconstruct");
		return -1;
	}
	return ancestry_vec_get(probe->cone, chain) >= cpos;
}
