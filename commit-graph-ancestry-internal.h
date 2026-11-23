#ifndef COMMIT_GRAPH_ANCESTRY_INTERNAL_H
#define COMMIT_GRAPH_ANCESTRY_INTERNAL_H

#include "hash.h"

struct commit;
struct commit_graph;
struct repository;

/*
 * The commit-graph ancestry store, a file that covers the commits of one
 * commit-graph layer and of all layers below it, keyed to that layer
 * (info/commit-graphs/graph-<layer-oid>.ancestry), answers ancestry queries
 * without walking history. It holds each commit's ancestor count, a
 * narrow chain cover of the commits, and periodic ancestry vectors
 * ("checkpoints") with per-merge deltas, from which |anc(a) & anc(b)| follows
 * by summing per-chain minima. See
 * Documentation/gitformat-commit-graph-ancestry.adoc for the format.
 *
 * This header holds what the ancestry vector helpers (commit-graph-ancestry.c)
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

static inline size_t ancestry_bits_size(uint32_t n, unsigned bits)
{
	return DIV_ROUND_UP((uint64_t)n * bits, 8);
}

/* The all-ones value of a `bits`-bit field, which encodes NONE. */
static inline uint64_t ancestry_none(unsigned bits)
{
	return (1ull << bits) - 1;
}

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

static inline uint32_t anchored_get(const struct anchored_vec *v, uint32_t k)
{
	uint32_t val = v->patch ? ancestry_vec_get(v->patch, k) : 0;

	/* Chain positions start at 1, so 0 means absent. */
	if (!val && v->anchor)
		val = ancestry_vec_get(v->anchor, k);
	return val;
}

struct ancestry_vec *ancestry_vec_dup(const struct ancestry_vec *src);
void ancestry_vec_max_into(struct ancestry_vec *dst,
			   const struct ancestry_vec *src,
			   struct ancestry_vec *merge_delta,
			   uint64_t *sum);

#endif
