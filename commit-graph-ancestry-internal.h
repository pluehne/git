#ifndef COMMIT_GRAPH_ANCESTRY_INTERNAL_H
#define COMMIT_GRAPH_ANCESTRY_INTERNAL_H

#include "hash.h"
#include "khash.h"

struct commit;
struct commit_graph;
struct repository;

/*
 * The commit-graph ancestry store, a chain of files that each cover the
 * commits of one or more commit-graph layers above the files below, keyed to
 * the top one (info/commit-graphs/graph-<layer-oid>.ancestry), answers
 * ancestry queries without walking history. It holds each commit's ancestor
 * count, a narrow chain cover of the commits, and periodic ancestry vectors
 * ("checkpoints") with per-merge deltas, from which |anc(a) & anc(b)| follows
 * by summing per-chain minima. See
 * Documentation/gitformat-commit-graph-ancestry.adoc for the format.
 *
 * This header holds what the reader and queries (commit-graph-ancestry.c)
 * and the builder and writer (commit-graph-ancestry-write.c) share.
 */
#define GRAPH_ANCESTRY_SIGNATURE 0x4347414e /* "CGAN" */
/*
 * Prototype files carry version 0x80 | 1 until the list accepts the format,
 * so that a released Git declines them instead of misreading them; the
 * series as posted writes version 1.
 */
#define GRAPH_ANCESTRY_VERSION 0x81
#define GRAPH_ANCESTRY_HEADER_SIZE 8

#define GRAPH_ANCESTRY_CHUNKID_LAYER 0x4c415952 /* "LAYR" */
#define GRAPH_ANCESTRY_CHUNKID_BASE 0x41424153 /* "ABAS" */
#define GRAPH_ANCESTRY_CHUNKID_WALK 0x57414c4b /* "WALK" */
#define GRAPH_ANCESTRY_CHUNKID_CHAIN 0x4348414e /* "CHAN" */
#define GRAPH_ANCESTRY_CHUNKID_JUMP 0x4a554d50 /* "JUMP" */
#define GRAPH_ANCESTRY_CHUNKID_FULL_INDEX 0x46434b49 /* "FCKI" */
#define GRAPH_ANCESTRY_CHUNKID_FULL_DATA 0x46434b44 /* "FCKD" */
#define GRAPH_ANCESTRY_CHUNKID_DELTA_INDEX 0x44434b49 /* "DCKI" */
#define GRAPH_ANCESTRY_CHUNKID_DELTA_DATA 0x44434b44 /* "DCKD" */
#define GRAPH_ANCESTRY_CHUNKID_MERGE_DELTA_INDEX 0x4d444c49 /* "MDLI" */
#define GRAPH_ANCESTRY_CHUNKID_MERGE_DELTA_DATA 0x4d444c44 /* "MDLD" */
#define GRAPH_ANCESTRY_CHUNKID_COUNT 0x434e5453 /* "CNTS" */
#define GRAPH_ANCESTRY_CHUNKID_EXTENDED 0x43455854 /* "CEXT" */
#define GRAPH_ANCESTRY_CHUNKID_CREATED 0x43435245 /* "CCRE" */
#define GRAPH_ANCESTRY_CHUNKID_POSITIONS 0x43504f53 /* "CPOS" */
/*
 * A CHAIN entry packs the chain ID, the chain position, and three walk flags,
 * from the most significant bit down.
 */
#define GRAPH_ANCESTRY_WALK_FLAG_BITS 3
#define GRAPH_ANCESTRY_WALK_END 4
#define GRAPH_ANCESTRY_WALK_MERGE_DELTA 2
#define GRAPH_ANCESTRY_WALK_CHECKPOINT 1
#define GRAPH_ANCESTRY_MAX_CHAIN_POS_BITS 29
#define GRAPH_ANCESTRY_WALK_NONE 0xffffffffu
#define GRAPH_ANCESTRY_WALK_CONTINUE 0xfffffffeu
#define GRAPH_ANCESTRY_NO_CHECKPOINT UINT32_MAX

/* Sizes of fixed-size chunk entries and of checkpoint record headers. */
#define GRAPH_ANCESTRY_LAYER_WIDTH 16	/* LAYR after the graph OID */
#define GRAPH_ANCESTRY_INDEX_WIDTH 8	/* walk index, end */
#define GRAPH_ANCESTRY_EXTENDED_WIDTH 12	/* chain ID, low, end */
#define GRAPH_ANCESTRY_CREATED_WIDTH 4	/* end */
#define GRAPH_ANCESTRY_FULL_HEADER 4	/* entry count */
#define GRAPH_ANCESTRY_DELTA_HEADER 8	/* entry count, base */

/* Field `i` of a column of `bits`-bit fields, packed from the high bit down. */
static inline uint64_t ancestry_get_bits(const unsigned char *p, uint64_t i,
					 unsigned bits)
{
	uint64_t off = i * bits;

	return get_be64(p + (off >> 3)) << (off & 7) >> (64 - bits);
}

static inline size_t ancestry_bits_size(uint32_t n, unsigned bits)
{
	return DIV_ROUND_UP((uint64_t)n * bits, 8);
}

/* The all-ones value of a `bits`-bit field, which encodes NONE. */
static inline uint64_t ancestry_none(unsigned bits)
{
	return (1ull << bits) - 1;
}

struct commit_graph_ancestry;

/* A sparse ancestry vector: chain ID -> highest reachable position, sorted. */
struct ancestry_vec {
	uint32_t *key;		/* chain IDs, ascending */
	uint32_t *val;		/* highest reachable position on that chain */
	uint32_t nr, alloc;
	int refcnt;		/* shared-ownership count; 1 at construction */
};

/* Allocate an empty ancestry vector owned by one holder. */
static inline struct ancestry_vec *ancestry_vec_new(void)
{
	struct ancestry_vec *v;
	CALLOC_ARRAY(v, 1);
	v->refcnt = 1;
	return v;
}

/* Share ownership of v (no copy); balanced by a later ancestry_vec_unref. */
static inline struct ancestry_vec *ancestry_vec_ref(struct ancestry_vec *v)
{
	if (v)
		v->refcnt++;
	return v;
}

static inline void ancestry_vec_unref(struct ancestry_vec *v)
{
	if (!v)
		return;
	if (--v->refcnt > 0)
		return;		/* still referenced elsewhere */
	free(v->key);
	free(v->val);
	free(v);
}

/* First index i in [lo, hi) with key[i] >= k, or hi if none. */
static inline size_t ancestry_vec_search(const struct ancestry_vec *v,
					  size_t lo, size_t hi, uint32_t k)
{
	while (lo < hi) {
		size_t mid = (lo + hi) / 2;

		if (v->key[mid] < k)
			lo = mid + 1;
		else
			hi = mid;
	}
	return lo;
}

/* First index i with key[i] >= k (v->nr if none); key[] is sorted ascending. */
static inline size_t ancestry_vec_lower_bound(const struct ancestry_vec *v,
					       uint32_t k)
{
	return ancestry_vec_search(v, 0, v->nr, k);
}

/* Highest recorded value on chain k, or 0 if absent. */
static inline uint32_t ancestry_vec_get(const struct ancestry_vec *v,
					uint32_t k)
{
	size_t lo = ancestry_vec_lower_bound(v, k);

	if (lo < v->nr && v->key[lo] == k)
		return v->val[lo];
	return 0;
}

/* Raise (k, val) keeping key[] sorted; a lower val never lowers an entry. */
static inline void ancestry_vec_raise(struct ancestry_vec *v, uint32_t k,
				      uint32_t val)
{
	size_t lo = ancestry_vec_lower_bound(v, k);

	if (lo < v->nr && v->key[lo] == k) {
		if (val > v->val[lo])
			v->val[lo] = val;
		return;
	}
	ALLOC_GROW(v->key, v->nr + 1, v->alloc);
	REALLOC_ARRAY(v->val, v->alloc);
	MOVE_ARRAY(v->key + lo + 1, v->key + lo, v->nr - lo);
	MOVE_ARRAY(v->val + lo + 1, v->val + lo, v->nr - lo);
	v->key[lo] = k;
	v->val[lo] = val;
	v->nr++;
}

/* Record a fold raising chain `key` from `old` to `val`. */
static inline void ancestry_fold_raise(struct ancestry_vec *merge_delta,
				       uint64_t *sum, uint32_t key,
				       uint32_t val, uint32_t old)
{
	if (merge_delta)
		ancestry_vec_raise(merge_delta, key, val);
	if (sum)
		*sum += val - old;
}

struct anchored_vec {
	struct ancestry_vec *anchor;
	struct ancestry_vec *patch;
	uint32_t anchor_chain, anchor_pos;	/* the anchor's commit */
};

/* A covered commit's vector as a shared anchor and the entries above it. */
struct ancestry_base_vector {
	struct ancestry_vec *anchor, *patch;
	uint32_t anchor_chain, anchor_pos;
};

#define ancestry_u32_hash(k) ((khint_t)(k))
#define ancestry_u32_equal(a, b) ((a) == (b))
KHASH_INIT(base_vectors, uint32_t, struct ancestry_base_vector, 1,
	   ancestry_u32_hash, ancestry_u32_equal)

static inline uint32_t anchored_get(const struct anchored_vec *v, uint32_t k)
{
	uint32_t val = v->patch ? ancestry_vec_get(v->patch, k) : 0;

	/* Chain positions start at 1, so 0 means absent. */
	if (!val && v->anchor)
		val = ancestry_vec_get(v->anchor, k);
	return val;
}

/*
 * A mapped, validated ancestry file. See
 * Documentation/gitformat-commit-graph-ancestry.adoc for its chunks.
 */
struct commit_graph_ancestry {
	void *map;			/* mmap base, or NULL */
	size_t map_size;
	const unsigned char *walk;	/* global walk index per position */
	/* packed chain entries in the layer's walk order */
	const unsigned char *chain;
	/* global (walk index, walk parent's walk index) per path end */
	const unsigned char *jumps;
	uint32_t num_jumps;
	unsigned pos_bits;		/* bits per position or count */
	unsigned chain_bits;		/* bits per CHAIN entry */
	unsigned chain_pos_bits;	/* bits of a chain position */
	const unsigned char *count;	/* ancestor count per slot */
	/* (chain ID, first position, end) per extended chain */
	const unsigned char *extended_chains;
	const unsigned char *created_chains;	/* end per created chain */
	const unsigned char *chain_positions;	/* global positions per slot */
	/* (walk index, end offset) per entry, then the entries' data */
	const unsigned char *full_index, *full_data;
	size_t full_data_size;
	uint32_t num_full;
	const unsigned char *delta_index, *delta_data;	/* NULL if absent */
	size_t delta_data_size;
	uint32_t num_delta;
	const unsigned char *merge_delta_index;
	const unsigned char *merge_delta_data;
	size_t merge_delta_data_size;
	uint32_t num_commits;		/* this layer's own commit count */
	uint32_t base_num_commits;	/* commits in all layers below */
	uint32_t num_checkpoints;	/* FULL and DELTA */
	uint32_t num_merge_deltas;
	uint32_t num_extended_chains;
	uint32_t num_created_chains;
	uint32_t base_chains;		/* chains created in all layers below */
	struct object_id base_layer_oid;	/* the layer below */
	/*
	 * The checksum of the base layer's store: one graph layer can carry
	 * different chain covers, so layers chain by content.
	 */
	struct object_id base_store_checksum;
	struct object_id checksum;		/* this file's trailer */
	/* next store down, or NULL at the base layer */
	struct commit_graph_ancestry *base_store;
	/* A live layer covers in memory what no stored layer does. */
	struct commit **live_commits;	/* by position in this layer */
	kh_oid_pos_t *live_pos;		/* object ID to position in layer */
	uint64_t max_pairs;		/* pairs a walk gathers at most */
	unsigned failed:1;
	unsigned live:1;
	unsigned live_failed:1;	/* a live layer over it could not be built */
};

/*
 * Cache of reconstructed vectors by walk index. A walk can stop at a cached
 * commit, as its vector holds the rest.
 */
struct ancestry_cache {
	struct ancestry_vec **slot;	/* owned vector per walk index */
	uint32_t size;			/* number of slots */
	uint32_t *cached;		/* cached walk indexes */
	size_t nr, alloc;
};

/* Total commits covered by an ancestry chain (the top store's upper bound). */
static inline uint32_t ancestry_total(const struct commit_graph_ancestry *top)
{
	return top->base_num_commits + top->num_commits;
}

/* Commits covered by stored layers, below the live layer if any. */
static inline uint32_t ancestry_stored_total(
	const struct commit_graph_ancestry *top)
{
	return top->live ? top->base_num_commits : ancestry_total(top);
}

/* EXTENDED entry `i`: chain ID, first chain position, and end slot. */
static inline const unsigned char *ancestry_extended(
	const struct commit_graph_ancestry *store, uint32_t i)
{
	return store->extended_chains +
	       st_mult(GRAPH_ANCESTRY_EXTENDED_WIDTH, i);
}

/* The end slot of CREATED entry `i`. */
static inline uint32_t ancestry_created_end(
	const struct commit_graph_ancestry *store, uint32_t i)
{
	return get_be32(store->created_chains +
			st_mult(GRAPH_ANCESTRY_CREATED_WIDTH, i));
}

/* A (chain id, latest) pair collected from a reconstruction path. */
struct ancestry_pair {
	uint32_t key, val;
};

/* Why a walk over stored layers stopped, see ancestry_gather(). */
enum ancestry_stop {
	ANCESTRY_STOP_ROOT,		/* after a root */
	ANCESTRY_STOP_REACHED,		/* at a commit that the bound reaches */
	ANCESTRY_STOP_CACHED,		/* at a vector in the cache */
	ANCESTRY_STOP_BASE_VECTOR,	/* at a reconstructed base vector */
	ANCESTRY_STOP_CHECKPOINT,	/* at a checkpoint */
	ANCESTRY_STOP_FOUND,		/* at an entry reaching the target */
};

struct ancestry_gather {
	struct ancestry_pair *pairs;
	size_t nr, alloc;
	uint32_t at;	/* walk index of the commit the walk stopped at */
	/* the FULL checkpoint that a checkpoint stop resolves to */
	const unsigned char *root, *root_end;
	uint32_t root_w;
	/* with a target position, stop at an entry that reaches it */
	uint32_t target_chain, target_pos;
};

/*
 * Why an ancestry file or a chain of them did not open, which readers trace
 * as "open-failed" and verify reports.
 */
enum ancestry_open_reason {
	ANCESTRY_OPEN_NONE = 0,	/* opened, or the tip file is missing */
	ANCESTRY_OPEN_CANNOT_OPEN,
	ANCESTRY_OPEN_TOO_SMALL,
	ANCESTRY_OPEN_SIGNATURE,
	ANCESTRY_OPEN_VERSION,
	ANCESTRY_OPEN_HASH_VERSION,
	ANCESTRY_OPEN_RESERVED,
	ANCESTRY_OPEN_CHUNK_LOOKUP,
	ANCESTRY_OPEN_LAYER,
	ANCESTRY_OPEN_STALE,
	ANCESTRY_OPEN_WIDTHS,
	ANCESTRY_OPEN_BASE,
	ANCESTRY_OPEN_CHUNK_SIZE,
	ANCESTRY_OPEN_PATH_END,
	ANCESTRY_OPEN_MISSING_BASE,
	ANCESTRY_OPEN_PARTITION,
	ANCESTRY_OPEN_COVER_KEY,
	ANCESTRY_OPEN_TOTAL,
};

/* The name that trace2 shows for `reason`. */
const char *ancestry_open_reason_name(enum ancestry_open_reason reason);

struct commit_graph_ancestry *open_deepest_ancestry_chain(
	struct repository *r, struct commit_graph *g,
	uint32_t *end_out, struct object_id *oid_out);
struct ancestry_vec *ancestry_vec_dup(const struct ancestry_vec *src);
void ancestry_vec_max_into(struct ancestry_vec *dst,
			   const struct ancestry_vec *src,
			   struct ancestry_vec *merge_delta,
			   uint64_t *sum);
void ancestry_cache_init(struct ancestry_cache *c, uint32_t size);
struct ancestry_vec *ancestry_cache_get(struct ancestry_cache *c,
					uint32_t walk);
void ancestry_cache_put(struct ancestry_cache *c, uint32_t walk,
			struct ancestry_vec *v);
void ancestry_cache_release(struct ancestry_cache *c);
int ancestry_missed(struct repository *r,
		    const struct commit_graph_ancestry *store,
		    struct commit *c);
int ancestry_covers(const struct commit_graph_ancestry *store,
		    struct commit *c, uint32_t *pos);
uint32_t ancestry_walk_of(const struct commit_graph_ancestry *top,
			  uint32_t pos);
const struct commit_graph_ancestry *ancestry_walk_entry(
	const struct commit_graph_ancestry *top, uint32_t w,
	uint32_t *chain, uint32_t *cpos, uint32_t *flags);
void ancestry_chain_at(const struct commit_graph_ancestry *top,
		       uint32_t pos, uint32_t *chain, uint32_t *cpos);
uint32_t ancestry_count_at(const struct commit_graph_ancestry *top,
			   uint32_t pos);
int parse_commit_graph_ancestry(struct repository *r,
				const unsigned char *data, size_t size,
				const struct object_id *layer_oid,
				struct commit_graph_ancestry *store,
				enum ancestry_open_reason *reason);
void ancestry_set_base_chains(struct commit_graph_ancestry *store);
struct commit_graph_ancestry *open_commit_graph_ancestry_chain(
	struct repository *r, const struct object_id *tip_oid,
	uint32_t expected_total, enum ancestry_open_reason *reason_out);
struct commit_graph_ancestry *ancestry_build_live(
	struct repository *r, struct commit_graph_ancestry *top,
	struct commit **tips, size_t n);
struct ancestry_vec *
ancestry_store_load(const unsigned char *p, const unsigned char *end,
		    const struct ancestry_vec *delta);
struct ancestry_vec *
ancestry_vec_coalesce_pairs(struct ancestry_pair *pairs, size_t npairs);
int ancestry_gather(const struct commit_graph_ancestry *store,
		    uint32_t w, struct ancestry_cache *cache,
		    kh_base_vectors_t *base_vectors,
		    const struct anchored_vec *bound,
		    struct ancestry_gather *g);

#endif
