#include "git-compat-util.h"
#include "config.h"
#include "csum-file.h"
#include "dir.h"
#include "gettext.h"
#include "hash.h"
#include "hex.h"
#include "khash.h"
#include "lockfile.h"
#include "commit.h"
#include "object.h"
#include "commit-graph.h"
#include "commit-graph-ancestry.h"
#include "commit-graph-ancestry-internal.h"
#include "odb.h"
#include "odb/source.h"
#include "path.h"
#include "progress.h"
#include "refs.h"
#include "trace2.h"
#include "varint.h"
#include "chunk-format.h"
#include "repo-settings.h"
#include "repository.h"
#include "strbuf.h"
#include "write-or-die.h"

struct ancestry_bit_writer {
	struct hashfile *f;
	uint64_t acc;
	unsigned n;
};

static void ancestry_write_bits(struct ancestry_bit_writer *w, uint64_t value,
				unsigned bits)
{
	w->acc = w->acc << bits | value;
	for (w->n += bits; w->n >= 8; w->n -= 8)
		hashwrite_u8(w->f, w->acc >> (w->n - 8));
}

static void ancestry_flush_bits(struct ancestry_bit_writer *w)
{
	if (w->n)
		hashwrite_u8(w->f, w->acc << (8 - w->n));
}

/*
 * Every FULL_SPACING-th checkpoint along a walk-parent path is full; the
 * others are deltas against their predecessor.
 */
#define GRAPH_ANCESTRY_FULL_SPACING 4

/*
 * Sort keys by generation, then commit date, with a stable LSD radix sort.
 * Commits that tie are unrelated, so their order does not matter.
 */
struct gen_sort_key {
	timestamp_t gen;
	timestamp_t date;
	uint32_t pos;
};

static void gen_radix_pass(const struct gen_sort_key *src,
			   struct gen_sort_key *dst, uint32_t nr,
			   int shift, int use_date, uint32_t *count)
{
	uint32_t i, sum = 0;

	memset(count, 0, st_mult(sizeof(*count), 65536));
	for (i = 0; i < nr; i++) {
		timestamp_t key = use_date ? src[i].date : src[i].gen;
		count[(key >> shift) & 0xffff]++;
	}
	for (i = 0; i < 65536; i++) {
		uint32_t c = count[i];
		count[i] = sum;
		sum += c;
	}
	for (i = 0; i < nr; i++) {
		timestamp_t key = use_date ? src[i].date : src[i].gen;
		dst[count[(key >> shift) & 0xffff]++] = src[i];
	}
}

static void ancestry_gen_radix_sort(struct gen_sort_key *keys, uint32_t nr)
{
	struct gen_sort_key *tmp, *cur = keys, *other;
	timestamp_t max[2] = { 0, 0 };
	uint32_t *count;

	if (nr < 2)
		return;
	for (uint32_t i = 0; i < nr; i++) {
		max[0] = keys[i].date > max[0] ? keys[i].date : max[0];
		max[1] = keys[i].gen > max[1] ? keys[i].gen : max[1];
	}

	ALLOC_ARRAY(tmp, nr);
	ALLOC_ARRAY(count, 65536);
	other = tmp;
	/* Secondary key (date) first, then primary (generation). */
	for (int key = 0; key < 2; key++)
		for (int shift = 0;
		     shift < 8 * (int)sizeof(timestamp_t) && max[key] >> shift;
		     shift += 16) {
			gen_radix_pass(cur, other, nr, shift, key == 0, count);
			SWAP(cur, other);
		}
	if (cur != keys)
		COPY_ARRAY(keys, cur, nr);
	free(tmp);
	free(count);
}

/*
 * Whether writes are configured and the store needs a rebuild. Maintenance
 * uses this as an auto condition, so that a skipped or failed write heals.
 */
int commit_graph_ancestry_stale(struct repository *r)
{
	struct commit_graph *g;
	struct commit_graph_ancestry *store;
	char *lock;
	int stale;

	prepare_repo_settings(r);
	if (!r->settings.commit_graph_write_ancestry)
		return 0;
	/* A graph without corrected dates cannot have a store. */
	if (!corrected_commit_dates_enabled(r))
		return 0;
	g = r->objects->commit_graph;
	/* The stores of an alternate's graph are its owner's to write. */
	if (g->odb_source != r->objects->sources)
		return 0;
	/*
	 * A lock means a write runs, or a killed one left it until the layer
	 * expires; a write now would only skip.
	 */
	lock = get_split_graph_filename_ext(r->objects->sources,
					    oid_to_hex(&g->oid), "ancestry.lock");
	stale = !file_exists(lock);
	free(lock);
	if (!stale)
		return 0;
	/*
	 * Probe the chain of the top layer, so that a top layer without a
	 * store and holes below it count as stale: the next write appends to
	 * the deepest chain that assembles; see write_ancestry_store().
	 */
	store = open_commit_graph_ancestry_chain(
		r, &g->oid, g->num_commits + g->num_commits_in_base, NULL);
	stale = !store;
	free_commit_graph_ancestry(store);
	return stale;
}

/*
 * Default checkpoint spacing K: every commit's ancestry vector is recoverable
 * within K walk-parent steps. A larger K makes the store smaller and the
 * deepest reconstruction slower. See commitGraph.ancestryCheckpointSpacing.
 */
#define GRAPH_ANCESTRY_CHECKPOINT_SPACING 2048
/*
 * A wider spacing would let a store without checkpoints, whose reads walk to
 * the roots and lose to the classic walk, pass for a valid one.
 */
#define GRAPH_ANCESTRY_MAX_CHECKPOINT_SPACING 65536

/* Like ancestry_vec_lower_bound(), for a key not below the one at `from`. */
static size_t ancestry_vec_gallop(const struct ancestry_vec *v, size_t from,
				  uint32_t k)
{
	size_t lo = from, hi, step = 1;

	while (lo + step < v->nr && v->key[lo + step] < k) {
		lo += step;
		step *= 2;
	}
	hi = lo + step < v->nr ? lo + step : v->nr;
	return ancestry_vec_search(v, lo, hi, k);
}

/* Remove chain k's entry, if any. */
static void ancestry_vec_remove(struct ancestry_vec *v, uint32_t k)
{
	size_t lo = ancestry_vec_lower_bound(v, k);

	if (lo == v->nr || v->key[lo] != k)
		return;
	MOVE_ARRAY(v->key + lo, v->key + lo + 1, v->nr - lo - 1);
	MOVE_ARRAY(v->val + lo, v->val + lo + 1, v->nr - lo - 1);
	v->nr--;
}

/* Append a vector's payload of (gap, value) varint pairs to sb. */
static void ancestry_vec_encode_buf(struct strbuf *sb,
				    const struct ancestry_vec *v)
{
	uint32_t prev = 0;

	for (uint32_t i = 0; i < v->nr; i++) {
		uint32_t gap = i ? v->key[i] - prev - 1 : v->key[i];
		unsigned char buf[16];
		int len = encode_varint(gap, buf);

		len += encode_varint(v->val[i], buf + len);
		strbuf_add(sb, buf, len);
		prev = v->key[i];
	}
}

/*
 * During a build, a vector is a shared, immutable anchor, the vector of its
 * nearest checkpoint, plus a small patch of entries above it, so that copies
 * and folds cost the size of the patch rather than the width. Before its first
 * checkpoint, a vector has no anchor. A reconstructed base vector whose patch
 * is longer than this is flattened into a new anchor.
 */
#define GRAPH_ANCESTRY_PATCH_CAP 2048

static void anchored_release(struct anchored_vec *v)
{
	ancestry_vec_unref(v->patch);
	ancestry_vec_unref(v->anchor);	/* shared anchors survive */
	v->patch = NULL;
	v->anchor = NULL;
}

static void anchored_dup(struct anchored_vec *dst,
			 const struct anchored_vec *src)
{
	dst->anchor = ancestry_vec_ref(src->anchor);
	dst->anchor_chain = src->anchor_chain;
	dst->anchor_pos = src->anchor_pos;
	dst->patch = src->patch ? ancestry_vec_dup(src->patch)
				: ancestry_vec_new();
}

/* Merged ascending (key, effective value) stream over anchor + patch. */
struct anchored_iter {
	const struct ancestry_vec *anchor, *patch;
	uint32_t ai, pi;
};

static int anchored_iter_next(struct anchored_iter *it, uint32_t *k,
			      uint32_t *val)
{
	int has_a = it->anchor && it->ai < it->anchor->nr;
	int has_p = it->patch && it->pi < it->patch->nr;

	if (!has_a && !has_p)
		return 0;
	if (has_p &&
	    (!has_a || it->patch->key[it->pi] <= it->anchor->key[it->ai])) {
		*k = it->patch->key[it->pi];
		*val = it->patch->val[it->pi];
		if (has_a && it->anchor->key[it->ai] == *k)
			it->ai++;	/* patch overrides the anchor entry */
		it->pi++;
	} else {
		*k = it->anchor->key[it->ai];
		*val = it->anchor->val[it->ai];
		it->ai++;
	}
	return 1;
}

/* Flatten into a fresh flat vector; patch entries exceed the anchor's. */
static struct ancestry_vec *anchored_materialize(const struct anchored_vec *v)
{
	struct ancestry_vec *m;

	if (!v->anchor)
		return v->patch ? ancestry_vec_dup(v->patch)
				: ancestry_vec_new();
	m = ancestry_vec_dup(v->anchor);
	if (v->patch)
		ancestry_vec_max_into(m, v->patch, NULL, NULL);
	return m;
}

/* Make vector b of the commit at chain position (chain, pos) v's anchor. */
static void anchored_set_anchor(struct anchored_vec *v, struct ancestry_vec *b,
				uint32_t chain, uint32_t pos)
{
	anchored_release(v);
	v->anchor = b;
	v->patch = ancestry_vec_new();
	v->anchor_chain = chain;
	v->anchor_pos = pos;
}

/*
 * Like ancestry_vec_max_into(). Vectors on the same anchor fold only src's
 * patch; others merge their full views.
 */
static void anchored_max_into(struct anchored_vec *dst,
			      const struct anchored_vec *src,
			      struct ancestry_vec *merge_delta, uint64_t *sum)
{
	struct anchored_iter si = { src->anchor, src->patch, 0, 0 };
	struct anchored_iter di = { dst->anchor, dst->patch, 0, 0 };
	struct ancestry_vec *raised;
	uint32_t sk, sv, dk, dv;
	int hs, hd;

	if (!dst->anchor && !src->anchor) {
		ancestry_vec_max_into(dst->patch, src->patch, merge_delta, sum);
		return;
	}
	/*
	 * An anchor is the vector of a commit, which every descendant's
	 * vector dominates. When src has none, or dst reaches the commit of
	 * src's anchor, only src's patch can add anything.
	 */
	if (!src->anchor || dst->anchor == src->anchor ||
	    anchored_get(dst, src->anchor_chain) >= src->anchor_pos) {
		const struct ancestry_vec *p = src->patch;
		size_t pi = 0, ai = 0;

		if (!p || !p->nr)
			return;
		/* src's keys ascend, so look them up with moving cursors. */
		raised = ancestry_vec_new();
		for (uint32_t i = 0; i < p->nr; i++) {
			uint32_t k = p->key[i], cur = 0;

			pi = ancestry_vec_gallop(dst->patch, pi, k);
			if (pi < dst->patch->nr && dst->patch->key[pi] == k) {
				cur = dst->patch->val[pi];
			} else if (dst->anchor) {
				ai = ancestry_vec_gallop(dst->anchor, ai, k);
				if (ai < dst->anchor->nr &&
				    dst->anchor->key[ai] == k)
					cur = dst->anchor->val[ai];
			}
			if (p->val[i] <= cur)
				continue;
			ancestry_vec_raise(raised, k, p->val[i]);
			ancestry_fold_raise(merge_delta, sum, k, p->val[i], cur);
		}
		ancestry_vec_max_into(dst->patch, raised, NULL, NULL);
		ancestry_vec_unref(raised);
		return;
	}

	raised = ancestry_vec_new();
	hs = anchored_iter_next(&si, &sk, &sv);
	hd = anchored_iter_next(&di, &dk, &dv);
	while (hs) {
		uint32_t cur;

		if (hd && dk < sk) {
			hd = anchored_iter_next(&di, &dk, &dv);
			continue;
		}
		cur = (hd && dk == sk) ? dv : 0;
		if (sv > cur) {
			ancestry_vec_raise(raised, sk, sv);
			ancestry_fold_raise(merge_delta, sum, sk, sv, cur);
		}
		if (hd && dk == sk)
			hd = anchored_iter_next(&di, &dk, &dv);
		hs = anchored_iter_next(&si, &sk, &sv);
	}
	ancestry_vec_max_into(dst->patch, raised, NULL, NULL);
	ancestry_vec_unref(raised);
}

static int ancestry_fold_bounded(const struct commit_graph_ancestry *store,
				 uint32_t pos, struct anchored_vec *v,
				 struct ancestry_vec *merge_delta,
				 uint64_t *sum, struct ancestry_cache *cache,
				 kh_base_vectors_t *base_vectors,
				 uint32_t *flattened);
static int ancestry_reconstruct_anchored(
	const struct commit_graph_ancestry *store, uint32_t w,
	struct ancestry_cache *cache, kh_base_vectors_t *base_vectors,
	uint32_t *flattened, struct anchored_vec *out);

/*
 * Set tip[k] to the highest position on chain k, for chains 0 to nr - 1, from
 * the topmost layer holding each. Returns -1 on a malformed store or a chain
 * no layer holds.
 */
static int ancestry_chain_tips(const struct commit_graph_ancestry *top,
			       uint32_t nr, uint32_t *tip)
{
	const struct commit_graph_ancestry *store;
	uint32_t left = nr;

	memset(tip, 0xff, st_mult(sizeof(*tip), nr));
	for (store = top; store && left; store = store->base_store) {
		uint32_t n = store->num_extended_chains, start = 0;

		for (uint32_t i = 0; i < n + store->num_created_chains; i++) {
			const unsigned char *e = i < n ? ancestry_extended(store, i)
						       : NULL;
			uint32_t chain = e ? get_be32(e) :
					 store->base_chains + (i - n);
			uint32_t lo = e ? get_be32(e + 4) : 1;
			uint32_t end = e ? get_be32(e + 8) :
				       ancestry_created_end(store, i - n);

			if (start > end || end > store->num_commits)
				return -1;
			if (chain < nr && tip[chain] == UINT32_MAX) {
				tip[chain] = lo + (end - start) - 1;
				left--;
			}
			start = end;
		}
	}
	return left ? -1 : 0;
}

/*
 * State for building checkpoints and merge-deltas in one pass in generation
 * order. A commit's vector is the elementwise maximum of its parents', with
 * its own chain raised to its position. A checkpoint encodes it, a merge
 * records what its other parents add, and it is freed after its last child.
 */
struct ancestry_checkpoint {
	uint32_t pos;
	uint32_t pred;		/* predecessor of a delta, or NO_CHECKPOINT */
	uint32_t depth;		/* deltas since the last full checkpoint */
	uint32_t nr;		/* entries in the payload */
	uint32_t len;		/* payload bytes */
	size_t offset;		/* in full_bytes or delta_bytes */
};

/* A merge-delta, encoded at merge_delta_bytes + offset. */
struct ancestry_merge_delta {
	uint32_t pos, len;
	size_t offset;
};

/*
 * A commit's open chain ends: the chains, other than its own, whose tips it
 * reaches, as (chain, tip position) pairs. Children share their parent's list.
 */
struct ancestry_chain_ends {
	uint32_t refcnt, nr;
	uint32_t e[FLEX_ARRAY];
};

/* The state of the chain assignment, see ancestry_choose_chain(). */
struct ancestry_chains {
	uint32_t nr, alloc;
	uint32_t *tip_pos;	/* per chain: the position of its tip */
	uint32_t *tip;		/* per chain: its tip, if known */
	uint32_t *seen;		/* per chain: 1 + its last listing commit */
	/* per commit: one more than the child its chain is kept for, or 0 */
	uint32_t *reserved_for;
	uint8_t *tier;		/* 1 HEAD, 2 branches and tags, 3 the rest */
	uint8_t *chain_tier;	/* per chain: the tier of its tip */
	uint32_t head;		/* HEAD's position, or UINT32_MAX */
	uint32_t max_ends;	/* chain ends a commit keeps */
	uint32_t *buf;		/* the chain ends of the current commit */
	uint32_t *found;	/* chain ends found in a vector */
	size_t found_alloc;
};

/* What the children of a commit still have to read. */
struct ancestry_frontier_entry {
	struct anchored_vec v;
	struct ancestry_chain_ends *ends;
	uint32_t depth;			/* steps since the last checkpoint */
	uint32_t last_checkpoint;	/* the nearest checkpoint */
};

/*
 * The frontier: the commits whose children have yet to read them. Few are on
 * it at a time, so their state sits in slots that a commit leaves to later
 * ones once its last child has read it.
 */
struct ancestry_frontier {
	uint32_t *slot;			/* per commit, one more than its slot */
	struct ancestry_frontier_entry *entry;
	uint32_t *unused;
	size_t nr, alloc, unused_nr, unused_alloc;
};

struct ancestry_build {
	struct ancestry_cache *base_cache;	/* reconstructed base vectors */
	kh_base_vectors_t *base_vectors;	/* base vectors by walk index */
	uint32_t flattened;			/* base vectors flattened */
	struct ancestry_frontier frontier;

	struct ancestry_checkpoint *checkpoints;	/* in build order */
	uint32_t num_checkpoints, checkpoints_alloc;
	struct strbuf full_bytes, delta_bytes;

	/* per-merge diffs vs walk parent, encoded as they are produced */
	struct ancestry_merge_delta *merge_deltas;
	uint32_t num_merge_deltas, merge_deltas_alloc;
	struct strbuf merge_delta_bytes;
};
#define ANCESTRY_BUILD_INIT { \
	.full_bytes = STRBUF_INIT, \
	.delta_bytes = STRBUF_INIT, \
	.merge_delta_bytes = STRBUF_INIT, \
}

/* Why a store was not written, which writes trace as "write-fallback". */
enum ancestry_write_reason {
	ANCESTRY_WRITE_OK = 0,
	ANCESTRY_WRITE_INVALID_GRAPH,
	ANCESTRY_WRITE_NON_MONOTONIC,
	ANCESTRY_WRITE_NO_CORRECTED_DATES,
	ANCESTRY_WRITE_CORRUPT_BASE,
	ANCESTRY_WRITE_CHAIN_TOO_LONG,
	ANCESTRY_WRITE_CHUNKS_TOO_LARGE,
	ANCESTRY_WRITE_TOO_WIDE,
	ANCESTRY_WRITE_LOCK_HELD,
	ANCESTRY_WRITE_UNWRITABLE,
};

struct ancestry_write_context {
	struct repository *r;
	struct commit_graph *g;
	enum ancestry_write_reason fallback_reason; /* why the write failed */
	const char *live_reason;	/* why a live layer was not built */
	const struct commit_graph_ancestry *base_store; /* NULL for a base */
	struct object_id base_layer_oid;
	uint32_t total, base_num_commits, num_commits, base_chains;

	/* commitGraph.ancestry* settings */
	uint32_t spacing;

	/* the layer's positions in generation order, and their parents */
	uint32_t *sorted;
	/* parent_pos[parent_start[i]..parent_start[i + 1]) are i's parents */
	uint32_t *parent_pos, *parent_start;
	size_t num_parent_pos;

	unsigned pos_bits, chain_bits, chain_pos_bits;
	uint32_t *chain_id, *chain_pos, *count;
	struct ancestry_chains chains;
	uint32_t *walk_of;	/* per local position: its global walk index */
	uint32_t *at_walk;	/* per local walk index: its local position */
	uint32_t *jump;		/* CONTINUE, NONE, or the walk parent's index */
	uint32_t num_jumps;
	unsigned char *walk_flags;
	uint32_t num_extended_chains, num_runs;
	uint32_t *run_chain, *run_lo, *run_end, *chain_positions;
	struct ancestry_build build;
	/* checkpoints and merge-deltas in walk order, and their data's size */
	uint32_t *full_order, *delta_order, *merge_delta_order;
	uint32_t num_full, num_delta;
	uint64_t full_size, delta_size, merge_delta_size;
	struct progress *progress;
	uint64_t progress_cnt;
	uint64_t vector_ends_scanned;	/* see ancestry_offer_vector_ends() */
	unsigned report_progress:1;
	unsigned live:1;	/* in memory; see ancestry_build_live() */
};

static int ancestry_checkpoint_spacing(struct repository *r)
{
	int spacing = 0;

	repo_config_get_int(r, "commitgraph.ancestrycheckpointspacing",
			    &spacing);
	if (spacing > GRAPH_ANCESTRY_MAX_CHECKPOINT_SPACING)
		return GRAPH_ANCESTRY_MAX_CHECKPOINT_SPACING;
	if (spacing >= 1)
		return spacing;
	return GRAPH_ANCESTRY_CHECKPOINT_SPACING;
}

/*
 * Take a checkpoint at `pos` of a vector materialized as full and encode it,
 * every GRAPH_ANCESTRY_FULL_SPACING-th along a walk-parent path in full, the
 * others as delta, its entries above the checkpoint pred. Returns its index.
 */
static uint32_t ancestry_push_checkpoint(struct ancestry_build *build,
					 uint32_t pos,
					 const struct ancestry_vec *delta,
					 const struct ancestry_vec *full,
					 uint32_t pred)
{
	struct ancestry_checkpoint *checkpoint;
	const struct ancestry_vec *payload = full;
	struct strbuf *sb = &build->full_bytes;
	uint32_t depth = 0;

	if (pred != GRAPH_ANCESTRY_NO_CHECKPOINT &&
	    build->checkpoints[pred].depth + 1 < GRAPH_ANCESTRY_FULL_SPACING) {
		depth = build->checkpoints[pred].depth + 1;
		payload = delta;
		sb = &build->delta_bytes;
	} else {
		pred = GRAPH_ANCESTRY_NO_CHECKPOINT;
	}

	ALLOC_GROW(build->checkpoints, build->num_checkpoints + 1,
		   build->checkpoints_alloc);
	checkpoint = &build->checkpoints[build->num_checkpoints];
	checkpoint->pos = pos;
	checkpoint->pred = pred;
	checkpoint->depth = depth;
	checkpoint->nr = payload->nr;
	checkpoint->offset = sb->len;
	ancestry_vec_encode_buf(sb, payload);
	checkpoint->len = sb->len - checkpoint->offset;
	return build->num_checkpoints++;
}

/* Encode merge-delta v of the commit at `pos`, and release v. */
static void ancestry_push_merge_delta(struct ancestry_build *build,
				      uint32_t pos,
				      struct ancestry_vec *v)
{
	struct ancestry_merge_delta *merge_delta;

	ALLOC_GROW(build->merge_deltas, build->num_merge_deltas + 1,
		   build->merge_deltas_alloc);
	merge_delta = &build->merge_deltas[build->num_merge_deltas++];
	merge_delta->pos = pos;
	merge_delta->offset = build->merge_delta_bytes.len;
	ancestry_vec_encode_buf(&build->merge_delta_bytes, v);
	merge_delta->len = build->merge_delta_bytes.len - merge_delta->offset;
	ancestry_vec_unref(v);
}

/*
 * The chain ID and position of a base-layer position. Returns -1 when the
 * base store holds a coordinate outside its own cover.
 */
static int ancestry_base_coord(const struct commit_graph_ancestry *base,
			       uint32_t base_chains, uint32_t pos,
			       uint32_t *chain, uint32_t *cpos)
{
	ancestry_chain_at(base, pos, chain, cpos);
	return *chain >= base_chains || !*cpos ? -1 : 0;
}

static void ancestry_chain_ends_unref(struct ancestry_chain_ends *l)
{
	if (l && !--l->refcnt)
		free(l);
}

static struct ancestry_frontier_entry *ancestry_frontier_get(
	struct ancestry_frontier *f, uint32_t pos)
{
	return f->slot[pos] ? &f->entry[f->slot[pos] - 1] : NULL;
}

/* Give pos a slot. The result is valid until the next call. */
static struct ancestry_frontier_entry *ancestry_frontier_add(
	struct ancestry_frontier *f, uint32_t pos)
{
	struct ancestry_frontier_entry *e;

	if (f->unused_nr) {
		f->slot[pos] = f->unused[--f->unused_nr] + 1;
	} else {
		ALLOC_GROW(f->entry, f->nr + 1, f->alloc);
		f->slot[pos] = ++f->nr;
	}
	e = &f->entry[f->slot[pos] - 1];
	memset(e, 0, sizeof(*e));
	e->last_checkpoint = GRAPH_ANCESTRY_NO_CHECKPOINT;
	return e;
}

static void ancestry_frontier_remove(struct ancestry_frontier *f, uint32_t pos)
{
	struct ancestry_frontier_entry *e = ancestry_frontier_get(f, pos);

	if (!e)
		return;
	anchored_release(&e->v);
	ancestry_chain_ends_unref(e->ends);
	e->ends = NULL;
	ALLOC_GROW(f->unused, f->unused_nr + 1, f->unused_alloc);
	f->unused[f->unused_nr++] = f->slot[pos] - 1;
	f->slot[pos] = 0;
}

static void ancestry_frontier_release(struct ancestry_frontier *f)
{
	for (size_t i = 0; i < f->nr; i++) {
		anchored_release(&f->entry[i].v);
		ancestry_chain_ends_unref(f->entry[i].ends);
	}
	free(f->slot);
	free(f->entry);
	free(f->unused);
	memset(f, 0, sizeof(*f));
}

/*
 * The frontier entry of parent position pos. A base-layer parent is
 * reconstructed on first use, and a wide one becomes its children's anchor.
 * Valid until the next call. Returns NULL on a malformed base store.
 */
static struct ancestry_frontier_entry *ancestry_frontier_parent(
	struct ancestry_write_context *ctx, uint32_t pos)
{
	struct ancestry_frontier_entry *e =
		ancestry_frontier_get(&ctx->build.frontier, pos);
	struct anchored_vec v = { 0 };

	if (e)
		return e;
	if (pos >= ctx->base_num_commits)
		BUG("parent %"PRIu32" is not on the frontier", pos);
	if (ancestry_reconstruct_anchored(
		    ctx->base_store, ancestry_walk_of(ctx->base_store, pos),
		    ctx->build.base_cache, ctx->build.base_vectors,
		    &ctx->build.flattened, &v))
		return NULL;
	e = ancestry_frontier_add(&ctx->build.frontier, pos);
	e->v = v;
	return e;
}

/*
 * Fold the parents of merge i other than walk_parent into v, and record what
 * they add in merge_delta, if not NULL, and *vsum. Returns -1 on a malformed
 * base store.
 */
static int ancestry_fold_other_parents(struct ancestry_write_context *ctx,
				       uint32_t i, uint32_t walk_parent,
				       struct anchored_vec *v,
				       struct ancestry_vec *merge_delta,
				       uint64_t *vsum)
{
	const uint32_t *parent_pos = ctx->parent_pos;
	uint32_t from = ctx->parent_start[i], to = ctx->parent_start[i + 1];

	for (uint32_t j = from; j < to; j++) {
		uint32_t other = parent_pos[j];
		struct ancestry_frontier_entry *other_entry;

		if (other == walk_parent)
			continue;
		/* A parent the vector reaches adds nothing. */
		if (anchored_get(v, ctx->chain_id[other]) >=
		    ctx->chain_pos[other])
			continue;
		/*
		 * A base parent that no other new commit needs walks only as
		 * far as it adds.
		 */
		if (other < ctx->base_num_commits &&
		    !ancestry_frontier_get(&ctx->build.frontier, other)) {
			if (ancestry_fold_bounded(ctx->base_store, other, v,
						  merge_delta, vsum,
						  ctx->build.base_cache,
						  ctx->build.base_vectors,
						  &ctx->build.flattened))
				return -1;
			continue;
		}
		other_entry = ancestry_frontier_parent(ctx, other);
		if (!other_entry)
			return -1;
		if (other_entry->v.patch)
			anchored_max_into(v, &other_entry->v, merge_delta,
					  vsum);
	}
	return 0;
}

/*
 * The parent of commit i with the most ancestors, the first on ties. Walks
 * and merge-deltas follow it, so a merge-delta holds what the others add.
 */
static uint32_t ancestry_walk_parent(struct ancestry_write_context *ctx,
				     uint32_t i)
{
	uint32_t from = ctx->parent_start[i], to = ctx->parent_start[i + 1];
	uint32_t best = GRAPH_ANCESTRY_WALK_NONE, best_count = 0;

	for (uint32_t j = from; j < to; j++) {
		uint32_t pp = ctx->parent_pos[j];
		uint32_t c = ctx->count[pp];

		if (best == GRAPH_ANCESTRY_WALK_NONE || c > best_count) {
			best = pp;
			best_count = c;
		}
	}
	return best;
}

/*
 * A commit continues a chain whose tip it reaches, if any, else it starts one.
 * The candidates are the parents' chains, then at most this many open chain
 * ends behind them; an end is open while its chain's tip has not moved.
 */
#define GRAPH_ANCESTRY_CHAIN_ENDS 1024
/* A live layer is discarded after its queries; its chains need only be few. */
#define GRAPH_ANCESTRY_LIVE_CHAIN_ENDS 32

static struct ancestry_chain_ends *ancestry_chain_ends_new(const uint32_t *e,
							   uint32_t nr)
{
	struct ancestry_chain_ends *l;

	if (!nr)
		return NULL;
	l = xmalloc(st_add(sizeof(*l), st_mult(2 * sizeof(uint32_t), nr)));
	l->refcnt = 1;
	l->nr = nr;
	COPY_ARRAY(l->e, e, 2 * nr);
	return l;
}

struct ancestry_tier_seed {
	struct ancestry_write_context *ctx;
	uint8_t tier;
};

static int ancestry_seed_tier(const struct reference *ref, void *data)
{
	struct ancestry_tier_seed *seed = data;
	struct ancestry_chains *c = &seed->ctx->chains;
	struct object_id oid;
	uint32_t pos;

	/* Peel only what is not a commit, as peeling reads the object. */
	if (!search_commit_pos_in_graph(ref->oid, seed->ctx->g, &pos) &&
	    (reference_get_peeled_oid(seed->ctx->r, ref, &oid) ||
	     !search_commit_pos_in_graph(&oid, seed->ctx->g, &pos)))
		return 0;
	if (seed->tier < c->tier[pos])
		c->tier[pos] = seed->tier;
	if (seed->tier == 1)
		c->head = pos;
	return 0;
}

/*
 * Rank commits by the refs that reach them: 1 for HEAD, 2 for branches and
 * tags, 3 for the rest. A commit continues no chain whose tip is in a better
 * tier, so that often-queried commits share few chains with the rest. An
 * incremental build tells only HEAD's cone from the rest, as commits often
 * arrive on pull requests before HEAD reaches them.
 */
static void ancestry_chains_tier(struct ancestry_write_context *ctx)
{
	struct ancestry_chains *c = &ctx->chains;
	struct ref_store *refs = get_main_ref_store(ctx->r);
	struct ancestry_tier_seed seed = { ctx, 1 };

	ALLOC_ARRAY(c->tier, ctx->total);
	memset(c->tier, 3, ctx->total);
	c->head = UINT32_MAX;
	if (ctx->live)
		return;
	refs_head_ref(refs, ancestry_seed_tier, &seed);
	if (!ctx->base_store) {
		seed.tier = 2;
		refs_for_each_branch_ref(refs, ancestry_seed_tier, &seed);
		refs_for_each_tag_ref(refs, ancestry_seed_tier, &seed);
	}
	for (uint32_t i = ctx->num_commits; i--; ) {
		uint32_t pos = ctx->sorted[i];

		for (uint32_t j = ctx->parent_start[i];
		     j < ctx->parent_start[i + 1]; j++) {
			uint32_t p = ctx->parent_pos[j];

			if (c->tier[pos] < c->tier[p])
				c->tier[p] = c->tier[pos];
		}
	}
}

/*
 * Reserve each commit's chain for its first-parent child with the longest
 * first-parent line ahead, the earliest on ties, so that a side branch that
 * starts first does not take the chain of the line that goes on.
 */
static void ancestry_chains_reserve(struct ancestry_write_context *ctx)
{
	struct ancestry_chains *c = &ctx->chains;
	uint32_t *ahead;

	CALLOC_ARRAY(ahead, ctx->total);
	CALLOC_ARRAY(c->reserved_for, ctx->total);
	for (uint32_t i = ctx->num_commits; i--; ) {
		uint32_t pos = ctx->sorted[i], p, kept;

		if (ctx->parent_start[i] == ctx->parent_start[i + 1])
			continue;
		p = ctx->parent_pos[ctx->parent_start[i]];
		kept = c->reserved_for[p];
		/* The child in the best tier comes first. */
		if (kept && c->tier[pos] != c->tier[kept - 1]) {
			if (c->tier[pos] > c->tier[kept - 1])
				continue;
		} else if (ahead[pos] + 1 < ahead[p]) {
			continue;
		}
		ahead[p] = ahead[pos] + 1;
		c->reserved_for[p] = pos + 1;
	}
	free(ahead);
}

/*
 * Start the chain assignment. An incremental build starts from the tips of
 * the base layers' chains and looks up the chains of the new commits' base
 * parents. Returns -1 on a malformed base store.
 */
static int ancestry_chains_init(struct ancestry_write_context *ctx)
{
	struct ancestry_chains *c = &ctx->chains;
	uint32_t nparents = ctx->parent_start[ctx->num_commits];
	uint64_t base_chains;

	ALLOC_ARRAY(ctx->chain_id, ctx->total);
	ALLOC_ARRAY(ctx->chain_pos, ctx->total);
	c->max_ends = ctx->live ? GRAPH_ANCESTRY_LIVE_CHAIN_ENDS
				: GRAPH_ANCESTRY_CHAIN_ENDS;
	ALLOC_ARRAY(c->buf, 2 * c->max_ends);
	ancestry_chains_tier(ctx);
	ancestry_chains_reserve(ctx);
	if (!ctx->base_store)
		return 0;
	/* No valid store has more chains than commits. */
	base_chains = (uint64_t)ctx->base_store->base_chains +
		      ctx->base_store->num_created_chains;
	if (base_chains > ctx->base_num_commits)
		return -1;
	c->nr = c->alloc = ctx->base_chains = base_chains;
	CALLOC_ARRAY(c->tip_pos, c->alloc);
	ALLOC_ARRAY(c->tip, c->alloc);
	CALLOC_ARRAY(c->seen, c->alloc);
	memset(c->tip, 0xff, st_mult(sizeof(*c->tip), c->alloc));
	/*
	 * A live layer starts new chains rather than extending stored ones,
	 * which needs no stored chain tips: position 0 is no chain's tip.
	 */
	if (!ctx->live && ancestry_chain_tips(ctx->base_store, c->nr, c->tip_pos))
		return -1;
	for (uint32_t j = 0; j < nparents; j++) {
		uint32_t p = ctx->parent_pos[j], k;

		if (p >= ctx->base_num_commits)
			continue;
		if (ancestry_base_coord(ctx->base_store, ctx->base_chains, p,
					&ctx->chain_id[p], &ctx->chain_pos[p]))
			return -1;
		ctx->count[p] = ancestry_count_at(ctx->base_store, p);
		if (!ctx->count[p])
			return -1;
		k = ctx->chain_id[p];
		if (c->tip_pos[k] != ctx->chain_pos[p])
			continue;
		/* Two commits at one tip: a corrupt base. */
		if (c->tip[k] != UINT32_MAX && c->tip[k] != p)
			return -1;
		c->tip[k] = p;
	}

	/*
	 * Only the base chains whose tip HEAD's cone in the new layer
	 * continues, or HEAD itself, are in tier 1; the others are open to
	 * every commit. Base commits take tier 1 from HEAD or from a new
	 * child in it.
	 */
	ALLOC_ARRAY(c->chain_tier, c->alloc);
	memset(c->chain_tier, 3, c->alloc);
	for (uint32_t j = 0; j <= nparents; j++) {
		uint32_t p = j < nparents ? ctx->parent_pos[j] : c->head, k, cpos;

		if (p >= ctx->base_num_commits || c->tier[p] != 1)
			continue;
		if (ancestry_base_coord(ctx->base_store, ctx->base_chains, p,
					&k, &cpos))
			return -1;
		if (c->tip_pos[k] == cpos)
			c->chain_tier[k] = 1;
	}
	return 0;
}

static void ancestry_chains_release(struct ancestry_chains *c)
{
	free(c->tip_pos);
	free(c->tip);
	free(c->seen);
	free(c->reserved_for);
	free(c->tier);
	free(c->chain_tier);
	free(c->buf);
	free(c->found);
	memset(c, 0, sizeof(*c));
}

/*
 * Whether the commit at pos may continue chain k: the chain is not kept for
 * another child, and its tip is in the commit's tier.
 */
static int ancestry_chain_free_for(const struct ancestry_chains *c, uint32_t k,
				   uint32_t pos)
{
	if (c->chain_tier[k] < c->tier[pos])
		return 0;
	return c->tip[k] == UINT32_MAX ||
	       !c->reserved_for[c->tip[k]] ||
	       c->reserved_for[c->tip[k]] == pos + 1;
}

/* Make the commit at pos the new tip of chain k. */
static void ancestry_chain_extend(struct ancestry_write_context *ctx,
				  uint32_t k, uint32_t pos)
{
	struct ancestry_chains *c = &ctx->chains;

	ctx->chain_id[pos] = k;
	ctx->chain_pos[pos] = ++c->tip_pos[k];
	c->tip[k] = pos;
	c->chain_tier[k] = c->tier[pos];
}

/*
 * Offer chain k, open if its tip is at position `at`, to the commit with index
 * i at position pos: the first open chain not reserved for another child
 * becomes its chain, the others its chain ends.
 */
static void ancestry_chain_offer(struct ancestry_chains *c, uint32_t i,
				 uint32_t pos, uint32_t k, uint32_t at,
				 uint32_t *chosen, uint32_t *n)
{
	if (*n == c->max_ends || c->tip_pos[k] != at ||
	    c->seen[k] == i + 1)
		return;
	c->seen[k] = i + 1;
	if (!ancestry_chain_free_for(c, k, pos))
		return;
	if (*chosen == UINT32_MAX) {
		*chosen = k;
		return;
	}
	c->buf[2 * *n] = k;
	c->buf[2 * *n + 1] = at;
	(*n)++;
}

/* The index of the j-th parent to visit, the walk parent w swapped first. */
static uint32_t ancestry_walk_first(uint32_t j, uint32_t w)
{
	return j == 0 ? w : j == w ? 0 : j;
}

/* The chain ends a parent on the frontier keeps, if any. */
static struct ancestry_chain_ends *ancestry_parent_ends(
	struct ancestry_write_context *ctx, uint32_t pos)
{
	struct ancestry_frontier_entry *e =
		ancestry_frontier_get(&ctx->build.frontier, pos);

	return e ? e->ends : NULL;
}

/*
 * The vector entries that ancestry_offer_vector_ends() scans in one build at
 * most, per commit of the layer and at least. Without a bound, many children
 * of one wide base commit would make the scans quadratic in its width.
 */
#define GRAPH_ANCESTRY_VECTOR_ENDS_PER_COMMIT 64
#define GRAPH_ANCESTRY_VECTOR_ENDS_FLOOR (1u << 24)

/*
 * Offer the chains whose tips v holds, newest first. Once the build has
 * scanned its budget of entries, offer none: the commits then start new
 * chains, which costs payload but never correctness.
 */
static void ancestry_offer_vector_ends(struct ancestry_write_context *ctx,
				       uint32_t i, uint32_t pos,
				       const struct anchored_vec *v,
				       uint32_t *chosen, uint32_t *n)
{
	struct ancestry_chains *c = &ctx->chains;
	struct anchored_iter it = { v->anchor, v->patch, 0, 0 };
	uint64_t budget = (uint64_t)ctx->num_commits *
			  GRAPH_ANCESTRY_VECTOR_ENDS_PER_COMMIT;
	uint32_t k, val;
	size_t nr = 0;

	if (budget < GRAPH_ANCESTRY_VECTOR_ENDS_FLOOR)
		budget = GRAPH_ANCESTRY_VECTOR_ENDS_FLOOR;
	if (ctx->vector_ends_scanned >= budget)
		return;
	while (anchored_iter_next(&it, &k, &val)) {
		if (++ctx->vector_ends_scanned == budget)
			trace2_data_intmax("ancestry", ctx->r,
					   "vector-ends-exhausted", budget);
		if (k < c->nr && val == c->tip_pos[k]) {
			ALLOC_GROW(c->found, nr + 1, c->found_alloc);
			c->found[nr++] = k;
		}
	}
	while (nr--)
		ancestry_chain_offer(c, i, pos, c->found[nr],
				     c->tip_pos[c->found[nr]], chosen, n);
}

static uint32_t ancestry_chain_new(struct ancestry_chains *c)
{
	if (c->nr == c->alloc) {
		c->alloc = alloc_nr(c->alloc);
		REALLOC_ARRAY(c->tip_pos, c->alloc);
		REALLOC_ARRAY(c->tip, c->alloc);
		REALLOC_ARRAY(c->seen, c->alloc);
		REALLOC_ARRAY(c->chain_tier, c->alloc);
	}
	c->tip_pos[c->nr] = 0;
	c->seen[c->nr] = 0;
	return c->nr++;
}

/*
 * Choose the chain of the commit with index i at position pos, whose vector v
 * holds what its parents reach, fill its coordinates, and set *ends to the
 * chain ends it keeps for its children. Returns the chain.
 */
static uint32_t ancestry_choose_chain(struct ancestry_write_context *ctx,
				      uint32_t i, uint32_t pos,
				      uint32_t walk_parent,
				      const struct anchored_vec *v,
				      struct ancestry_chain_ends **ends)
{
	struct ancestry_chains *c = &ctx->chains;
	const uint32_t *parent = ctx->parent_pos + ctx->parent_start[i];
	uint32_t nparents = ctx->parent_start[i + 1] - ctx->parent_start[i];
	uint32_t chosen = UINT32_MAX, n = 0, w = 0;

	if (nparents == 1) {
		uint32_t k = ctx->chain_id[parent[0]];

		if (c->tip_pos[k] == ctx->chain_pos[parent[0]] &&
		    ancestry_chain_free_for(c, k, pos)) {
			ancestry_chain_extend(ctx, k, pos);
			*ends = ancestry_parent_ends(ctx, parent[0]);
			if (*ends)
				(*ends)->refcnt++;
			return k;
		}
	}

	while (w < nparents && parent[w] != walk_parent)
		w++;

	/*
	 * A merge continues the chain of a branch it merges, which its
	 * merge-delta then leaves out, and gives up the chain kept for it.
	 */
	for (uint32_t j = 1; j < nparents && chosen == UINT32_MAX; j++) {
		uint32_t p = parent[ancestry_walk_first(j, w)];

		ancestry_chain_offer(c, i, pos, ctx->chain_id[p],
				     ctx->chain_pos[p], &chosen, &n);
	}
	if (chosen != UINT32_MAX && c->reserved_for[parent[0]] == pos + 1)
		c->reserved_for[parent[0]] = 0;

	/* Else a chain kept for this commit comes first. */
	if (nparents && c->reserved_for[parent[0]] == pos + 1)
		ancestry_chain_offer(c, i, pos, ctx->chain_id[parent[0]],
				     ctx->chain_pos[parent[0]], &chosen, &n);

	for (uint32_t j = 0; j < nparents; j++) {
		uint32_t p = parent[ancestry_walk_first(j, w)];

		ancestry_chain_offer(c, i, pos, ctx->chain_id[p],
				     ctx->chain_pos[p], &chosen, &n);
	}
	for (uint32_t j = 0; j < nparents; j++) {
		const struct ancestry_chain_ends *l =
			ancestry_parent_ends(ctx, parent[ancestry_walk_first(j, w)]);

		for (uint32_t t = 0; l && t < l->nr; t++)
			ancestry_chain_offer(c, i, pos, l->e[2 * t],
					     l->e[2 * t + 1], &chosen, &n);
	}

	/*
	 * Base commits keep no chain ends; find them in the vector instead,
	 * except in a live layer, whose chains only need to be correct.
	 */
	for (uint32_t j = 0; !ctx->live && j < nparents; j++) {
		if (parent[j] < ctx->base_num_commits) {
			ancestry_offer_vector_ends(ctx, i, pos, v, &chosen, &n);
			break;
		}
	}

	if (chosen == UINT32_MAX)
		chosen = ancestry_chain_new(c);
	ancestry_chain_extend(ctx, chosen, pos);
	*ends = ancestry_chain_ends_new(c->buf, n);
	return chosen;
}

/*
 * Take a checkpoint of the vector v of the commit at pos on chain `own`, a
 * delta against pred if v is anchored there, and anchor v at it. Returns the
 * checkpoint's index.
 */
static uint32_t ancestry_take_checkpoint(struct ancestry_write_context *ctx,
					 uint32_t pos, uint32_t own,
					 struct anchored_vec *v, uint32_t pred)
{
	struct ancestry_build *build = &ctx->build;
	struct ancestry_vec *checkpoint = anchored_materialize(v);

	/*
	 * Every checkpoint becomes the anchor of its descendants, so a later
	 * checkpoint's patch is its delta against this one.
	 */
	if (pred != GRAPH_ANCESTRY_NO_CHECKPOINT) {
		uint32_t ppos = build->checkpoints[pred].pos;

		if (!v->anchor || v->anchor_chain != ctx->chain_id[ppos] ||
		    v->anchor_pos != ctx->chain_pos[ppos])
			pred = GRAPH_ANCESTRY_NO_CHECKPOINT;
	}
	pred = ancestry_push_checkpoint(build, pos, v->patch, checkpoint, pred);
	anchored_set_anchor(v, checkpoint, own, ctx->chain_pos[pos]);
	return pred;
}

static void ancestry_base_vectors_free(kh_base_vectors_t *base_vectors)
{
	struct ancestry_base_vector e;

	kh_foreach_value(base_vectors, e, {
		ancestry_vec_unref(e.anchor);
		ancestry_vec_unref(e.patch);
	});
	kh_destroy_base_vectors(base_vectors);
}

/*
 * A history too wide for the store, where merges change many chains each,
 * gives up once its checkpoints and merge-deltas take this many bytes per
 * commit of the layer, or the floor. Real histories take less than 10 bytes.
 */
#define GRAPH_ANCESTRY_PAYLOAD_PER_COMMIT 256
#define GRAPH_ANCESTRY_PAYLOAD_FLOOR (1024 * 1024)

static uint64_t ancestry_payload_budget(uint32_t nr)
{
	uint64_t budget = (uint64_t)nr * GRAPH_ANCESTRY_PAYLOAD_PER_COMMIT;

	if (budget < GRAPH_ANCESTRY_PAYLOAD_FLOOR)
		budget = GRAPH_ANCESTRY_PAYLOAD_FLOOR;
	return git_env_ulong("GIT_TEST_COMMIT_GRAPH_ANCESTRY_PAYLOAD_BUDGET", budget);
}

static int ancestry_over_budget(struct ancestry_write_context *ctx,
				uint64_t budget)
{
	const struct ancestry_build *build = &ctx->build;

	if ((uint64_t)build->full_bytes.len + build->delta_bytes.len +
	    build->merge_delta_bytes.len <= budget)
		return 0;
	ctx->fallback_reason = ANCESTRY_WRITE_TOO_WIDE;
	return 1;
}

/*
 * Build the checkpoints and merge-deltas of the `nr` commits in `sorted`, in
 * generation order: all commits in a full build, the new layer's in an
 * incremental one. Returns -1 to give up.
 */
static int ancestry_build_vectors(struct ancestry_write_context *ctx)
{
	struct ancestry_build *build = &ctx->build;
	uint32_t total = ctx->total, base_num_commits = ctx->base_num_commits;
	uint32_t nr = ctx->num_commits, *count = ctx->count;
	const uint32_t *parent_start = ctx->parent_start;
	uint32_t *children_left;
	uint64_t budget = ancestry_payload_budget(nr);
	int ret = 0;
	struct ancestry_cache base_cache;

	/* Only incremental builds reconstruct base vectors. */
	ancestry_cache_init(&base_cache, base_num_commits);
	build->base_cache = &base_cache;
	build->base_vectors = kh_init_base_vectors();

	CALLOC_ARRAY(build->frontier.slot, total);
	CALLOC_ARRAY(children_left, total);	/* unconsumed children */

	/* Every parent starts with all of its children unconsumed. */
	for (uint32_t j = 0; j < parent_start[nr]; j++)
		children_left[ctx->parent_pos[j]]++;

	if (ancestry_chains_init(ctx)) {
		ret = -1;
		goto out;
	}

	for (uint32_t i = 0; i < nr; i++) {
		uint32_t pos = ctx->sorted[i];
		uint32_t own;
		uint32_t pfrom = parent_start[i], pto = parent_start[i + 1];
		uint32_t nparents = pto - pfrom;
		int is_checkpoint = 0, is_merge = nparents >= 2;
		uint32_t walk_parent, old_own, depth = 0;
		uint32_t pred = GRAPH_ANCESTRY_NO_CHECKPOINT;
		uint64_t vsum;
		struct anchored_vec v = { 0 };
		struct ancestry_chain_ends *ends;
		struct ancestry_vec *merge_delta = NULL;

		display_progress(ctx->progress, i + 1);
		walk_parent = nparents ? ancestry_walk_parent(ctx, i) : pos;

		if (nparents == 0) {
			v.patch = ancestry_vec_new();
			vsum = 0;
		} else {
			struct ancestry_frontier_entry *parent_entry =
				ancestry_frontier_parent(ctx, walk_parent);

			if (!parent_entry) {
				ret = -1;
				goto out;
			}

			/*
			 * Every spacing-th walk-parent step from a root, or
			 * from the base layers, is a checkpoint; roots are
			 * not. A delta checkpoint is stored against the
			 * nearest checkpoint along the walk-parent path, and
			 * delta chains never leave their layer.
			 */
			if (walk_parent >= base_num_commits) {
				depth = parent_entry->depth + 1;
				pred = parent_entry->last_checkpoint;
			} else {
				depth = 1;
			}
			is_checkpoint = depth >= ctx->spacing;
			if (is_checkpoint)
				depth = 0;

			/*
			 * Steal the walk parent's vector from its last child,
			 * else copy it, and fold in the other parents. Folding
			 * may move parent_entry.
			 */
			if (children_left[walk_parent] == 1 &&
			    parent_entry->v.patch &&
			    parent_entry->v.patch->refcnt == 1) {
				v = parent_entry->v;
				memset(&parent_entry->v, 0, sizeof(v));
			} else {
				anchored_dup(&v, &parent_entry->v);
			}
			vsum = count[walk_parent];
			if (is_merge && !is_checkpoint)
				merge_delta = ancestry_vec_new();
			if (is_merge &&
			    ancestry_fold_other_parents(ctx, i, walk_parent,
							&v, merge_delta,
							&vsum)) {
				anchored_release(&v);
				ancestry_vec_unref(merge_delta);
				ret = -1;
				goto out;
			}
		}

		/*
		 * Choose the commit's chain and raise it. Merge-deltas leave it
		 * out, as readers take it from the Chain chunk.
		 */
		own = ancestry_choose_chain(ctx, i, pos, walk_parent, &v,
					    &ends);
		old_own = anchored_get(&v, own);
		if (ctx->chain_pos[pos] > old_own) {
			ancestry_vec_raise(v.patch, own, ctx->chain_pos[pos]);
			ancestry_fold_raise(NULL, &vsum, own,
					    ctx->chain_pos[pos], old_own);
		}
		if (merge_delta)
			ancestry_vec_remove(merge_delta, own);
		/* Only a corrupt base yields more ancestors than commits. */
		if (vsum > ctx->total) {
			anchored_release(&v);
			ancestry_vec_unref(merge_delta);
			ancestry_chain_ends_unref(ends);
			ret = -1;
			goto out;
		}
		count[pos] = (uint32_t)vsum;

		if (is_checkpoint)
			pred = ancestry_take_checkpoint(ctx, pos, own, &v,
							pred);
		else if (merge_delta && merge_delta->nr)
			ancestry_push_merge_delta(build, pos, merge_delta);
		else
			ancestry_vec_unref(merge_delta);

		/* Release the parents whose last child was c. */
		for (uint32_t j = pfrom; j < pto; j++) {
			uint32_t pp = ctx->parent_pos[j];

			if (children_left[pp] && --children_left[pp] == 0)
				ancestry_frontier_remove(&build->frontier, pp);
		}

		/* Keep the state for descendants; a tip's is freed now. */
		if (children_left[pos]) {
			struct ancestry_frontier_entry *e =
				ancestry_frontier_add(&build->frontier, pos);

			e->v = v;
			e->ends = ends;
			e->depth = depth;
			e->last_checkpoint = pred;
		} else {
			anchored_release(&v);
			ancestry_chain_ends_unref(ends);
		}
		if (ancestry_over_budget(ctx, budget)) {
			ret = -1;
			goto out;
		}
	}

out:
	ancestry_frontier_release(&build->frontier);
	free(children_left);
	ancestry_cache_release(&base_cache);
	build->base_cache = NULL;
	ancestry_base_vectors_free(build->base_vectors);
	build->base_vectors = NULL;
	ancestry_chains_release(&ctx->chains);
	return ret;
}

/*
 * Lay out a layer's commits in walk order: walk-parent paths from a heavy-path
 * decomposition, each contiguous, so that a reconstruction walk reads
 * consecutive Chain entries. Returns -1 when a walk parent in the base has no
 * walk index.
 */
static int ancestry_walk_order(struct ancestry_write_context *ctx)
{
	const uint32_t *sorted = ctx->sorted;
	uint32_t nr = ctx->num_commits;
	uint32_t base_num_commits = ctx->base_num_commits;
	const struct commit_graph_ancestry *base_store = ctx->base_store;
	uint32_t *walk_of, *at_walk, *jump;
	uint32_t *walk_parent, *size, *heavy, w = 0;
	int ret = 0;

	ALLOC_ARRAY(walk_of, nr);
	ALLOC_ARRAY(at_walk, nr);
	ALLOC_ARRAY(jump, nr);
	ctx->walk_of = walk_of;
	ctx->at_walk = at_walk;
	ctx->jump = jump;
	ALLOC_ARRAY(walk_parent, nr);
	ALLOC_ARRAY(size, nr);
	ALLOC_ARRAY(heavy, nr);
	for (uint32_t i = 0; i < nr; i++) {
		uint32_t l = sorted[i] - base_num_commits;

		walk_parent[l] = ancestry_walk_parent(ctx, i);
		size[l] = 1;
		heavy[l] = GRAPH_ANCESTRY_WALK_NONE;
	}
	/* Children come after their parents in `sorted`. */
	for (uint32_t i = nr; i--; ) {
		uint32_t l = sorted[i] - base_num_commits;
		uint32_t parent = walk_parent[l];

		if (parent != GRAPH_ANCESTRY_WALK_NONE &&
		    parent >= base_num_commits)
			size[parent - base_num_commits] += size[l];
	}
	for (uint32_t i = 0; i < nr; i++) {
		uint32_t l = sorted[i] - base_num_commits;
		uint32_t parent = walk_parent[l];

		if (parent == GRAPH_ANCESTRY_WALK_NONE ||
		    parent < base_num_commits)
			continue;
		parent -= base_num_commits;
		if (heavy[parent] == GRAPH_ANCESTRY_WALK_NONE ||
		    size[l] > size[heavy[parent]])
			heavy[parent] = l;
	}
	/* A path starts at each commit without a heavy child. */
	for (uint32_t i = nr; i--; ) {
		uint32_t c = sorted[i] - base_num_commits;

		if (heavy[c] != GRAPH_ANCESTRY_WALK_NONE)
			continue;
		for (;;) {
			uint32_t parent = walk_parent[c];

			walk_of[c] = base_num_commits + w;
			at_walk[w++] = c;
			if (parent == GRAPH_ANCESTRY_WALK_NONE ||
			    parent < base_num_commits ||
			    heavy[parent - base_num_commits] != c)
				break;
			c = parent - base_num_commits;
		}
	}
	if (w != nr)
		BUG("walk order covers %"PRIu32" of %"PRIu32" commits", w, nr);
	for (uint32_t l = 0; l < nr; l++) {
		uint32_t parent = walk_parent[l];

		if (parent == GRAPH_ANCESTRY_WALK_NONE) {
			jump[l] = GRAPH_ANCESTRY_WALK_NONE;
		} else if (parent >= base_num_commits) {
			jump[l] = heavy[parent - base_num_commits] == l
				  ? GRAPH_ANCESTRY_WALK_CONTINUE
				  : walk_of[parent - base_num_commits];
		} else {
			jump[l] = base_store ?
				  ancestry_walk_of(base_store, parent) :
				  GRAPH_ANCESTRY_WALK_NONE;
			if (jump[l] >= base_num_commits) {
				ret = -1;
				break;
			}
		}
		if (jump[l] != GRAPH_ANCESTRY_WALK_CONTINUE)
			ctx->num_jumps++;
	}
	free(walk_parent);
	free(size);
	free(heavy);
	return ret;
}

static int write_ancestry_chunk_layer(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;

	hashwrite(f, ctx->g->oid.hash, ctx->r->hash_algo->rawsz);
	hashwrite_be32(f, ctx->num_commits);
	hashwrite_be32(f, ctx->base_num_commits);
	hashwrite_be32(f, ctx->spacing);
	hashwrite_u8(f, ctx->pos_bits);
	hashwrite_u8(f, ctx->chain_bits);
	hashwrite_u8(f, ctx->chain_pos_bits);
	hashwrite_u8(f, 0);
	return 0;
}

static int write_ancestry_chunk_base(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	const struct commit_graph_ancestry *base = ctx->base_store;
	size_t rawsz = ctx->r->hash_algo->rawsz;

	hashwrite(f, ctx->base_layer_oid.hash, rawsz);
	hashwrite(f, base->checksum.hash, rawsz);
	return 0;
}

static int write_ancestry_chunk_walk(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	struct ancestry_bit_writer w = { .f = f };

	for (uint32_t i = 0; i < ctx->num_commits; i++) {
		ancestry_write_bits(&w, ctx->walk_of[i], ctx->pos_bits);
		display_progress(ctx->progress, ++ctx->progress_cnt);
	}
	ancestry_flush_bits(&w);
	return 0;
}

static int write_ancestry_chunk_chain(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	struct ancestry_bit_writer w = { .f = f };

	for (uint32_t i = 0; i < ctx->num_commits; i++) {
		uint32_t l = ctx->at_walk[i];
		uint64_t e = (uint64_t)ctx->chain_id[ctx->base_num_commits + l]
				     << ctx->chain_pos_bits |
			     ctx->chain_pos[ctx->base_num_commits + l];

		e = e << GRAPH_ANCESTRY_WALK_FLAG_BITS | ctx->walk_flags[l];
		if (ctx->jump[l] != GRAPH_ANCESTRY_WALK_CONTINUE)
			e |= GRAPH_ANCESTRY_WALK_END;
		ancestry_write_bits(&w, e, ctx->chain_bits);
		display_progress(ctx->progress, ++ctx->progress_cnt);
	}
	ancestry_flush_bits(&w);
	return 0;
}

static int write_ancestry_chunk_jump(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	struct ancestry_bit_writer w = { .f = f };

	for (uint32_t i = 0; i < ctx->num_commits; i++) {
		uint32_t l = ctx->at_walk[i];
		uint64_t parent = ctx->jump[l];

		if (parent == GRAPH_ANCESTRY_WALK_CONTINUE)
			continue;
		if (parent == GRAPH_ANCESTRY_WALK_NONE)
			parent = ancestry_none(ctx->pos_bits);
		ancestry_write_bits(&w, ctx->base_num_commits + i, ctx->pos_bits);
		ancestry_write_bits(&w, parent, ctx->pos_bits);
	}
	ancestry_flush_bits(&w);
	return 0;
}

/* The global walk index of the layer's commit at pos. */
static uint32_t ancestry_walk_key(const struct ancestry_write_context *ctx,
				  uint32_t pos)
{
	return ctx->walk_of[pos - ctx->base_num_commits];
}

/* An index chunk: the walk index and end offset of each checkpoint. */
static void ancestry_write_index(struct hashfile *f,
				 const struct ancestry_write_context *ctx,
				 const uint32_t *order, uint32_t n,
				 uint32_t header)
{
	uint64_t end = 0;

	for (uint32_t i = 0; i < n; i++) {
		const struct ancestry_checkpoint *checkpoint =
			&ctx->build.checkpoints[order[i]];

		end += header + checkpoint->len;
		hashwrite_be32(f, ancestry_walk_key(ctx, checkpoint->pos));
		hashwrite_be32(f, end);
	}
}

static int write_ancestry_chunk_full_index(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;

	ancestry_write_index(f, ctx, ctx->full_order, ctx->num_full,
			     GRAPH_ANCESTRY_FULL_HEADER);
	return 0;
}

static int write_ancestry_chunk_full_data(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	const struct ancestry_build *build = &ctx->build;

	for (uint32_t i = 0; i < ctx->num_full; i++) {
		const struct ancestry_checkpoint *checkpoint =
			&build->checkpoints[ctx->full_order[i]];

		hashwrite_be32(f, checkpoint->nr);
		hashwrite(f, build->full_bytes.buf + checkpoint->offset,
			  checkpoint->len);
	}
	return 0;
}

static int write_ancestry_chunk_delta_index(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;

	ancestry_write_index(f, ctx, ctx->delta_order, ctx->num_delta,
			     GRAPH_ANCESTRY_DELTA_HEADER);
	return 0;
}

static int write_ancestry_chunk_delta_data(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	const struct ancestry_build *build = &ctx->build;

	for (uint32_t i = 0; i < ctx->num_delta; i++) {
		const struct ancestry_checkpoint *checkpoint =
			&build->checkpoints[ctx->delta_order[i]];

		hashwrite_be32(f, checkpoint->nr);
		hashwrite_be32(f, ancestry_walk_key(ctx,
			build->checkpoints[checkpoint->pred].pos));
		hashwrite(f, build->delta_bytes.buf + checkpoint->offset,
			  checkpoint->len);
	}
	return 0;
}

static int write_ancestry_chunk_merge_delta_index(struct hashfile *f,
						  void *data)
{
	struct ancestry_write_context *ctx = data;
	const struct ancestry_build *build = &ctx->build;
	uint64_t end = 0;

	for (uint32_t i = 0; i < build->num_merge_deltas; i++) {
		const struct ancestry_merge_delta *merge_delta =
			&build->merge_deltas[ctx->merge_delta_order[i]];

		end += merge_delta->len;
		hashwrite_be32(f, ancestry_walk_key(ctx, merge_delta->pos));
		hashwrite_be32(f, end);
	}
	return 0;
}

static int write_ancestry_chunk_merge_delta_data(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	const struct ancestry_build *build = &ctx->build;

	for (uint32_t i = 0; i < build->num_merge_deltas; i++) {
		const struct ancestry_merge_delta *merge_delta =
			&build->merge_deltas[ctx->merge_delta_order[i]];

		hashwrite(f, build->merge_delta_bytes.buf + merge_delta->offset,
			  merge_delta->len);
	}
	return 0;
}

static int write_ancestry_chunk_count(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	struct ancestry_bit_writer w = { .f = f };

	for (uint32_t i = 0; i < ctx->num_commits; i++) {
		ancestry_write_bits(&w, ctx->count[ctx->chain_positions[i]],
				    ctx->pos_bits);
		display_progress(ctx->progress, ++ctx->progress_cnt);
	}
	ancestry_flush_bits(&w);
	return 0;
}

static int write_ancestry_chunk_extended(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;

	for (uint32_t i = 0; i < ctx->num_extended_chains; i++) {
		hashwrite_be32(f, ctx->run_chain[i]);
		hashwrite_be32(f, ctx->run_lo[i]);
		hashwrite_be32(f, ctx->run_end[i]);
	}
	return 0;
}

static int write_ancestry_chunk_created(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;

	for (uint32_t i = ctx->num_extended_chains; i < ctx->num_runs; i++)
		hashwrite_be32(f, ctx->run_end[i]);
	return 0;
}

static int write_ancestry_chunk_positions(struct hashfile *f, void *data)
{
	struct ancestry_write_context *ctx = data;
	struct ancestry_bit_writer w = { .f = f };

	for (uint32_t i = 0; i < ctx->num_commits; i++) {
		ancestry_write_bits(&w, ctx->chain_positions[i], ctx->pos_bits);
		display_progress(ctx->progress, ++ctx->progress_cnt);
	}
	ancestry_flush_bits(&w);
	return 0;
}

static void ancestry_write_context_release(struct ancestry_write_context *ctx)
{
	free(ctx->sorted);
	free(ctx->parent_pos);
	free(ctx->parent_start);
	free(ctx->count);
	free(ctx->build.checkpoints);
	strbuf_release(&ctx->build.full_bytes);
	strbuf_release(&ctx->build.delta_bytes);
	free(ctx->build.merge_deltas);
	strbuf_release(&ctx->build.merge_delta_bytes);
	free(ctx->chain_id);
	free(ctx->chain_pos);
	free(ctx->walk_of);
	free(ctx->at_walk);
	free(ctx->jump);
	free(ctx->walk_flags);
	free(ctx->run_chain);
	free(ctx->run_lo);
	free(ctx->run_end);
	free(ctx->chain_positions);
	free(ctx->full_order);
	free(ctx->delta_order);
	free(ctx->merge_delta_order);
}

/* Lock the store. Returns -2 when the lock is held, as another write runs. */
static int ancestry_write_lock(struct repository *r, struct lock_file *lk,
			       char *filename, int quiet)
{
	if (safe_create_leading_directories(r, filename)) {
		if (!quiet)
			error_errno(_("unable to create leading directories of %s"),
				    filename);
		return -1;
	}
	if (repo_hold_lock_file_for_update_mode(r, lk, filename, 0, 0444) >= 0)
		return 0;
	if (errno != EEXIST) {
		if (!quiet)
			error_errno(_("unable to create '%s.lock'"), filename);
		return -1;
	}
	if (!quiet)
		warning(_("skipping the ancestry store, as '%s.lock' exists\n"
			  "If no other Git process is running, remove the file "
			  "and try again."), filename);
	return -2;
}

/*
 * Read the layer's commits from the commit graph, sorted by generation, then
 * commit date, with their parents' positions. Fails on a corrupt graph or one
 * whose generations old Git wrote out of order.
 */
static int ancestry_write_load(struct ancestry_write_context *ctx)
{
	uint32_t nr = ctx->num_commits, base = ctx->base_num_commits;
	struct gen_sort_key *keys;
	uint32_t *start, *parents = NULL;
	size_t num_parents = 0, alloc = 0;
	int ret = -1;

	ALLOC_ARRAY(keys, nr);
	ALLOC_ARRAY(start, (size_t)nr + 1);
	for (uint32_t l = 0; l < nr; l++) {
		start[l] = num_parents;
		keys[l].pos = base + l;
		if (load_commit_graph_entry(ctx->g, base + l, &keys[l].date,
					    &keys[l].gen, &parents,
					    &num_parents, &alloc) ||
		    num_parents >= UINT32_MAX)
			goto corrupt;
	}
	start[nr] = num_parents;

	for (uint32_t l = 0; l < nr; l++) {
		for (uint32_t j = start[l]; j < start[l + 1]; j++) {
			uint32_t p = parents[j];
			timestamp_t gen, date;

			if (p >= ctx->total)
				goto corrupt;
			if (p >= base)
				gen = keys[p - base].gen;
			else if (load_commit_graph_entry(ctx->g, p, &date, &gen,
							 NULL, NULL, NULL))
				goto corrupt;
			if (gen >= keys[l].gen) {
				ctx->fallback_reason = ANCESTRY_WRITE_NON_MONOTONIC;
				goto out;
			}
		}
	}

	ancestry_gen_radix_sort(keys, nr);
	ALLOC_ARRAY(ctx->sorted, nr);
	ALLOC_ARRAY(ctx->parent_start, (size_t)nr + 1);
	ALLOC_ARRAY(ctx->parent_pos, num_parents);
	for (uint32_t i = 0; i < nr; i++) {
		uint32_t l = keys[i].pos - base;

		ctx->sorted[i] = keys[i].pos;
		ctx->parent_start[i] = ctx->num_parent_pos;
		for (uint32_t j = start[l]; j < start[l + 1]; j++)
			ctx->parent_pos[ctx->num_parent_pos++] = parents[j];
	}
	ctx->parent_start[nr] = ctx->num_parent_pos;
	ret = 0;
	goto out;

corrupt:
	ctx->fallback_reason = ANCESTRY_WRITE_INVALID_GRAPH;
out:
	free(keys);
	free(start);
	free(parents);
	return ret;
}

/*
 * Lay out the positions array: one run per chain this layer holds, as chain
 * extension is append-only, with extended chains (IDs below base_chains) first.
 */
static int ancestry_write_runs(struct ancestry_write_context *ctx)
{
	uint32_t base_num_commits = ctx->base_num_commits;
	uint32_t num_commits = ctx->num_commits;
	uint32_t *lo_of, *run_of;
	uint32_t i, t, nruns = 0, end = 0;
	int bad = 0;

	CALLOC_ARRAY(lo_of, ctx->total);
	CALLOC_ARRAY(run_of, ctx->total);
	for (i = 0; i < num_commits; i++) {
		uint32_t c = ctx->chain_pos[base_num_commits + i];

		t = ctx->chain_id[base_num_commits + i];
		if (!run_of[t]++)
			nruns++;
		if (!lo_of[t] || c < lo_of[t])
			lo_of[t] = c;
	}
	ALLOC_ARRAY(ctx->run_chain, nruns);
	ALLOC_ARRAY(ctx->run_lo, nruns);
	ALLOC_ARRAY(ctx->run_end, nruns);
	/* Chain IDs are below the commit count. */
	for (i = 0, t = 0; i < nruns; i++, t++) {
		while (!run_of[t])
			t++;
		ctx->run_chain[i] = t;
		ctx->run_lo[i] = lo_of[t];
		end += run_of[t];
		ctx->run_end[i] = end;
		run_of[t] = i;	/* repurpose: chain -> run */
		if (t < ctx->base_chains)
			ctx->num_extended_chains++;
		else if (t != ctx->base_chains + i - ctx->num_extended_chains ||
			 lo_of[t] != 1)
			BUG("created chain IDs are not dense");
	}
	ctx->num_runs = nruns;

	ALLOC_ARRAY(ctx->chain_positions, num_commits);
	/*
	 * Only a corrupt base store can map two commits to one slot, leaving
	 * another unset, so detect that and give up.
	 */
	memset(ctx->chain_positions, 0xff,
	       st_mult(sizeof(uint32_t), num_commits));
	for (i = 0; i < num_commits; i++) {
		uint32_t s = run_of[ctx->chain_id[base_num_commits + i]];
		uint32_t start = s ? ctx->run_end[s - 1] : 0;
		uint32_t off = ctx->chain_pos[base_num_commits + i] -
			       ctx->run_lo[s];

		if (off >= ctx->run_end[s] - start ||
		    ctx->chain_positions[start + off] != UINT32_MAX) {
			if (!ctx->base_store)
				BUG("layer's chain positions not contiguous on chain %"PRIu32,
				    ctx->chain_id[base_num_commits + i]);
			bad = 1;
			break;
		}
		ctx->chain_positions[start + off] = base_num_commits + i;
	}
	free(lo_of);
	free(run_of);
	return bad ? -1 : 0;
}

/*
 * Positions and counts take the fewest bits that hold every global position
 * and leave all ones free for NONE.
 */
static int ancestry_write_widths(struct ancestry_write_context *ctx)
{
	uint32_t max_chain = 0, max_pos = 1;

	for (uint32_t i = ctx->base_num_commits; i < ctx->total; i++) {
		if (ctx->chain_id[i] > max_chain)
			max_chain = ctx->chain_id[i];
		if (ctx->chain_pos[i] > max_pos)
			max_pos = ctx->chain_pos[i];
	}
	if (max_pos >> GRAPH_ANCESTRY_MAX_CHAIN_POS_BITS) {
		ctx->fallback_reason = ANCESTRY_WRITE_CHAIN_TOO_LONG;
		return -1;
	}
	/* Leave all-ones free, and make Jump padding shorter than an entry. */
	ctx->pos_bits = log2u((uint64_t)ctx->total + 1) + 1;
	if (ctx->pos_bits < 4)
		ctx->pos_bits = 4;
	ctx->chain_pos_bits = log2u(max_pos) + 1;
	ctx->chain_bits = log2u(max_chain) + 1 + ctx->chain_pos_bits +
			  GRAPH_ANCESTRY_WALK_FLAG_BITS;
	if (ctx->chain_bits > 57) {
		ctx->fallback_reason = ANCESTRY_WRITE_CHAIN_TOO_LONG;
		return -1;
	}
	return 0;
}

/*
 * Flag the commits of checkpoints and merge-deltas, list them in walk order,
 * and measure their data, which must fit the indexes' 32-bit end offsets.
 */
static int ancestry_write_sizes(struct ancestry_write_context *ctx)
{
	const struct ancestry_build *build = &ctx->build;
	uint32_t n = build->num_checkpoints, num_merge_deltas = 0;
	uint32_t *record;

	CALLOC_ARRAY(record, ctx->num_commits);
	CALLOC_ARRAY(ctx->walk_flags, ctx->num_commits);
	for (uint32_t i = 0; i < n; i++) {
		uint32_t l = build->checkpoints[i].pos - ctx->base_num_commits;

		record[l] = i;
		ctx->walk_flags[l] |= GRAPH_ANCESTRY_WALK_CHECKPOINT;
	}
	/* A checkpoint never has a merge-delta. */
	for (uint32_t i = 0; i < build->num_merge_deltas; i++) {
		uint32_t l = build->merge_deltas[i].pos - ctx->base_num_commits;

		record[l] = i;
		ctx->walk_flags[l] |= GRAPH_ANCESTRY_WALK_MERGE_DELTA;
	}

	ALLOC_ARRAY(ctx->full_order, n);
	ALLOC_ARRAY(ctx->delta_order, n);
	ALLOC_ARRAY(ctx->merge_delta_order, build->num_merge_deltas);
	for (uint32_t w = 0; w < ctx->num_commits; w++) {
		uint32_t l = ctx->at_walk[w], idx = record[l];
		const struct ancestry_checkpoint *checkpoint;

		if (ctx->walk_flags[l] & GRAPH_ANCESTRY_WALK_MERGE_DELTA) {
			ctx->merge_delta_size += build->merge_deltas[idx].len;
			ctx->merge_delta_order[num_merge_deltas++] = idx;
			continue;
		}
		if (!(ctx->walk_flags[l] & GRAPH_ANCESTRY_WALK_CHECKPOINT))
			continue;
		checkpoint = &build->checkpoints[idx];
		if (checkpoint->pred != GRAPH_ANCESTRY_NO_CHECKPOINT) {
			ctx->delta_size += GRAPH_ANCESTRY_DELTA_HEADER +
					   checkpoint->len;
			ctx->delta_order[ctx->num_delta++] = idx;
		} else {
			ctx->full_size += GRAPH_ANCESTRY_FULL_HEADER +
					  checkpoint->len;
			ctx->full_order[ctx->num_full++] = idx;
		}
	}
	free(record);

	if (ctx->full_size > UINT32_MAX || ctx->delta_size > UINT32_MAX ||
	    ctx->merge_delta_size > UINT32_MAX) {
		ctx->fallback_reason = ANCESTRY_WRITE_CHUNKS_TOO_LARGE;
		return -1;
	}
	return 0;
}

/*
 * Build the layer of the loaded commits and lay out its chunks. A failure
 * without a reason of its own stems from a corrupt base.
 */
static int ancestry_write_layer(struct ancestry_write_context *ctx)
{
	int ret;

	ctx->spacing = ancestry_checkpoint_spacing(ctx->r);
	CALLOC_ARRAY(ctx->count, ctx->total);
	trace2_region_enter("ancestry", "vectors", ctx->r);
	if (ctx->report_progress)
		ctx->progress = start_delayed_progress(
			ctx->r, _("Computing ancestry vectors"),
			ctx->num_commits);
	ret = ancestry_build_vectors(ctx);
	stop_progress(&ctx->progress);
	trace2_region_leave("ancestry", "vectors", ctx->r);
	if (ctx->build.flattened)
		trace2_data_intmax("ancestry", ctx->r, "flattened-vectors",
				   ctx->build.flattened);
	if (!ret)
		ret = ancestry_walk_order(ctx);
	/* The remaining phases need only positions. */
	FREE_AND_NULL(ctx->sorted);
	FREE_AND_NULL(ctx->parent_pos);
	FREE_AND_NULL(ctx->parent_start);
	if (!ret)
		ret = ancestry_write_runs(ctx);
	if (!ret)
		ret = ancestry_write_widths(ctx);
	if (!ret)
		ret = ancestry_write_sizes(ctx);
	if (ret && !ctx->fallback_reason)
		ctx->fallback_reason = ANCESTRY_WRITE_CORRUPT_BASE;
	return ret;
}

/*
 * Assemble the store in memory, where a hashfile cannot fail, so that write
 * errors return to the caller instead of dying. A live layer needs no hash.
 */
static void ancestry_write_chunks_to(struct ancestry_write_context *ctx,
				     struct strbuf *buf)
{
	struct repository *r = ctx->r;
	size_t hashsz = r->hash_algo->rawsz;
	uint32_t num_merge_deltas = ctx->build.num_merge_deltas;
	struct hashfd_options opts = { .sink = buf };
	struct hashfile *f = hashfd_ext(r->hash_algo, -1, "<memory>", &opts);
	struct chunkfile *cf;

	f->skip_hash = ctx->live;
	cf = init_chunkfile(f);

	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_LAYER,
		  hashsz + GRAPH_ANCESTRY_LAYER_WIDTH,
		  write_ancestry_chunk_layer);
	/* Key the layer to the content of the base store. */
	if (ctx->base_store)
		add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_BASE, 2 * hashsz,
			  write_ancestry_chunk_base);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_WALK,
		  ancestry_bits_size(ctx->num_commits, ctx->pos_bits),
		  write_ancestry_chunk_walk);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_CHAIN,
		  ancestry_bits_size(ctx->num_commits, ctx->chain_bits),
		  write_ancestry_chunk_chain);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_JUMP,
		  ancestry_bits_size(ctx->num_jumps, 2 * ctx->pos_bits),
		  write_ancestry_chunk_jump);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_FULL_INDEX,
		  st_mult(GRAPH_ANCESTRY_INDEX_WIDTH, ctx->num_full),
		  write_ancestry_chunk_full_index);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_FULL_DATA, ctx->full_size,
		  write_ancestry_chunk_full_data);
	if (ctx->num_delta) {
		add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_DELTA_INDEX,
			  st_mult(GRAPH_ANCESTRY_INDEX_WIDTH,
				  ctx->num_delta),
			  write_ancestry_chunk_delta_index);
		add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_DELTA_DATA,
			  ctx->delta_size, write_ancestry_chunk_delta_data);
	}
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_MERGE_DELTA_INDEX,
		  st_mult(GRAPH_ANCESTRY_INDEX_WIDTH, num_merge_deltas),
		  write_ancestry_chunk_merge_delta_index);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_MERGE_DELTA_DATA,
		  ctx->merge_delta_size,
		  write_ancestry_chunk_merge_delta_data);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_COUNT,
		  ancestry_bits_size(ctx->num_commits, ctx->pos_bits),
		  write_ancestry_chunk_count);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_EXTENDED,
		  st_mult(GRAPH_ANCESTRY_EXTENDED_WIDTH,
			  ctx->num_extended_chains),
		  write_ancestry_chunk_extended);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_CREATED,
		  st_mult(GRAPH_ANCESTRY_CREATED_WIDTH,
			  ctx->num_runs - ctx->num_extended_chains),
		  write_ancestry_chunk_created);
	add_chunk(cf, GRAPH_ANCESTRY_CHUNKID_POSITIONS,
		  ancestry_bits_size(ctx->num_commits, ctx->pos_bits),
		  write_ancestry_chunk_positions);

	hashwrite_be32(f, GRAPH_ANCESTRY_SIGNATURE);
	hashwrite_u8(f, GRAPH_ANCESTRY_VERSION);
	hashwrite_u8(f, oid_version(r->hash_algo));
	hashwrite_u8(f, get_num_chunks(cf));
	hashwrite_u8(f, 0); /* reserved */
	/* The walk, chain, count, and position chunks tick per commit. */
	if (ctx->report_progress)
		ctx->progress = start_delayed_progress(
			r, _("Writing ancestry store"),
			st_mult(4, ctx->num_commits));
	write_chunkfile(cf, ctx);
	stop_progress(&ctx->progress);
	free_chunkfile(cf);
	finalize_hashfile(f, NULL, FSYNC_COMPONENT_NONE, CSUM_HASH_IN_STREAM);
}

/*
 * Write the store into the lock file and commit it. The commit graph is
 * already written, so a failure here must not die.
 */
static int ancestry_write_chunks(struct ancestry_write_context *ctx,
				 struct lock_file *lk)
{
	struct repository *r = ctx->r;
	struct strbuf buf = STRBUF_INIT;
	int fd = get_lock_file_fd(lk);
	int ret;

	trace2_region_enter("ancestry", "store-write", r);
	ancestry_write_chunks_to(ctx, &buf);
	if (write_in_full(fd, buf.buf, buf.len) < 0 ||
	    fsync_component(FSYNC_COMPONENT_COMMIT_GRAPH, fd) < 0)
		ret = -1;
	else
		ret = commit_lock_file(lk);
	strbuf_release(&buf);
	trace2_region_leave("ancestry", "store-write", r);
	return ret;
}

static const struct {
	const char *name, *message;
} ancestry_write_reasons[] = {
	[ANCESTRY_WRITE_OK] = { NULL, N_("unknown error") },
	[ANCESTRY_WRITE_INVALID_GRAPH] = { "invalid-graph",
		N_("the commit-graph is corrupt") },
	[ANCESTRY_WRITE_NON_MONOTONIC] = { "non-monotonic",
		N_("the commit-graph has generation numbers out of order") },
	[ANCESTRY_WRITE_NO_CORRECTED_DATES] = { "no-corrected-dates",
		N_("the commit-graph lacks corrected commit dates, set "
		   "commitGraph.generationVersion to 2 and rewrite it") },
	[ANCESTRY_WRITE_CORRUPT_BASE] = { "corrupt-base",
		N_("an ancestry store below it is corrupt") },
	[ANCESTRY_WRITE_CHAIN_TOO_LONG] = { "chain-too-long",
		N_("the history exceeds the format's chain limits") },
	[ANCESTRY_WRITE_CHUNKS_TOO_LARGE] = { "chunks-too-large",
		N_("a chunk would exceed 4 GiB") },
	[ANCESTRY_WRITE_TOO_WIDE] = { "too-wide",
		N_("the history is too wide") },
	[ANCESTRY_WRITE_LOCK_HELD] = { "lock-held",
		N_("another process holds its lock") },
	[ANCESTRY_WRITE_UNWRITABLE] = { "unwritable",
		N_("its file could not be written") },
};

/*
 * Write the ancestry store of g, building only the layer above the deepest base
 * that assembles. Returns -1 on failure, which never fails the commit graph
 * write.
 */
static int write_ancestry_store(struct odb_source *source,
				enum commit_graph_write_flags flags,
				enum ancestry_write_reason *reason)
{
	struct repository *r = source->odb->repo;
	struct ancestry_write_context ctx = {
		.r = r,
		.report_progress = !!(flags & COMMIT_GRAPH_WRITE_PROGRESS),
		.build = ANCESTRY_BUILD_INIT,
	};
	/*
	 * Writes implied by config would report the same failure on every run,
	 * so only an explicit --ancestry reports why it failed.
	 */
	int quiet = !(flags & COMMIT_GRAPH_WRITE_ANCESTRY);
	struct commit_graph *g, *own = NULL;
	uint32_t total;
	struct commit_graph_ancestry *base_chain = NULL, *done;
	uint32_t base_num_commits = 0;
	struct lock_file lk = LOCK_INIT;
	char *filename = NULL;
	int ret;

	/*
	 * Under --object-dir, build for that directory's own graph rather than
	 * the one the repository reads.
	 */
	corrected_commit_dates_enabled(r);
	g = r->objects->commit_graph;
	if (g && g->odb_source != source) {
		own = read_commit_graph_one(source);
		if (own)
			g = own;
	}

	/*
	 * Without a graph there is nothing to build (-2), and neither is there
	 * for one that belongs to another object directory, such as a fork's
	 * alternate, which writes its own stores. A graph without corrected
	 * dates is a failed build (-1).
	 */
	if (!g || !g->num_commits || g->odb_source != source) {
		ret = -2;
		goto cleanup;
	}
	if (!g->read_generation_data) {
		ctx.fallback_reason = ANCESTRY_WRITE_NO_CORRECTED_DATES;
		ret = -1;
		goto cleanup;
	}
	ctx.g = g;
	total = ctx.total = g->num_commits + g->num_commits_in_base;

	/*
	 * Build on the deepest base that assembles: this one path appends
	 * layers, repairs holes, and rebuilds after graph layers merge. A base
	 * of no commits means a full build, one of all commits a fresh store.
	 */
	base_chain = open_deepest_ancestry_chain(r, g, &base_num_commits,
						 &ctx.base_layer_oid);
	if (base_num_commits == total) {
		ret = 0;
		goto cleanup;
	}

	/* Lock before building, so that concurrent writers build once. */
	filename = get_split_graph_filename_ext(source, oid_to_hex(&g->oid),
						"ancestry");
	ret = ancestry_write_lock(r, &lk, filename, quiet);
	if (ret) {
		ctx.fallback_reason = ret == -2 ? ANCESTRY_WRITE_LOCK_HELD
					      : ANCESTRY_WRITE_UNWRITABLE;
		goto cleanup;
	}
	/* Another writer may have finished the store before we locked. */
	done = open_commit_graph_ancestry_chain(r, &g->oid, total, NULL);
	if (done) {
		free_commit_graph_ancestry(done);
		ret = 0;
		goto cleanup;
	}

	for (;;) {
		ctx.base_store = base_chain;
		ctx.base_num_commits = base_num_commits;
		ctx.num_commits = total - base_num_commits;

		/* Load only the commits above the base, reused as is. */
		trace2_region_enter("ancestry", "load-sort", r);
		ret = ancestry_write_load(&ctx);
		trace2_region_leave("ancestry", "load-sort", r);
		if (!ret)
			ret = ancestry_write_layer(&ctx);
		if (!ret || !base_chain ||
		    ctx.fallback_reason != ANCESTRY_WRITE_CORRUPT_BASE)
			break;

		/*
		 * Every append over a corrupt base would fail the same way,
		 * so build the whole chain over again, above no base.
		 */
		trace2_data_string("ancestry", r, "write-fallback",
				   ancestry_write_reasons[ctx.fallback_reason].name);
		ancestry_write_context_release(&ctx);
		ctx = (struct ancestry_write_context) {
			.r = r,
			.g = g,
			.report_progress = !!(flags & COMMIT_GRAPH_WRITE_PROGRESS),
			.build = ANCESTRY_BUILD_INIT,
			.total = total,
		};
		free_commit_graph_ancestry(base_chain);
		base_chain = NULL;
		base_num_commits = 0;
	}
	if (!ret) {
		ret = ancestry_write_chunks(&ctx, &lk);
		if (ret)
			ctx.fallback_reason = ANCESTRY_WRITE_UNWRITABLE;
		else
			trace2_data_intmax("ancestry", r,
					   ctx.base_store ? "delta-build"
							  : "full-build", 1);
	}
cleanup:
	if (ctx.fallback_reason) {
		trace2_data_string("ancestry", r, "write-fallback",
				   ancestry_write_reasons[ctx.fallback_reason].name);
		*reason = ctx.fallback_reason;
	}
	rollback_lock_file(&lk);
	free(filename);
	ancestry_write_context_release(&ctx);
	free_commit_graph_ancestry(base_chain);
	free_commit_graph(own);
	return ret;
}

/* Whether a layer of g from source has an ancestry file. */
int commit_graph_has_ancestry(struct commit_graph *g,
			      struct odb_source *source)
{
	for (; g; g = g->base_graph) {
		char *name;
		int found;

		if (g->odb_source != source)
			continue;
		name = get_split_graph_filename_ext(source, oid_to_hex(&g->oid),
						    "ancestry");
		found = file_exists(name);
		free(name);
		if (found)
			return 1;
	}
	return 0;
}

/*
 * Write the store after a commit graph write, for --ancestry or
 * commitGraph.writeAncestry. A build that fails does not fail the graph write.
 */
void write_commit_graph_ancestry(struct odb_source *source,
				 enum commit_graph_write_flags flags, int keep)
{
	struct repository *r = source->odb->repo;
	enum ancestry_write_reason reason = ANCESTRY_WRITE_OK;
	int ret;

	if (flags & COMMIT_GRAPH_NO_WRITE_ANCESTRY)
		return;
	prepare_repo_settings(r);
	if (!(flags & COMMIT_GRAPH_WRITE_ANCESTRY) &&
	    !r->settings.commit_graph_write_ancestry && !keep)
		return;
	/* A write that adds nothing leaves the graph open; reload it. */
	close_commit_graph(r->objects);
	r->objects->commit_graph_attempted = 0;

	/* Sub-phase regions nest inside this one. */
	trace2_region_enter("ancestry", "write", r);
	ret = write_ancestry_store(source, flags, &reason);
	trace2_region_leave("ancestry", "write", r);

	/* A skipped build (-2) has already said why if asked to. */
	if (!ret || ret == -2)
		return;
	/* Automatic builds trace a failure instead of warning on every run. */
	if (flags & COMMIT_GRAPH_WRITE_ANCESTRY)
		warning(_("commit-graph written, but the ancestry store "
			  "could not be written: %s"),
			_(ancestry_write_reasons[reason].message));
	else
		trace2_data_intmax("ancestry", r,
				   "write-failed", 1);
}

/*
 * Add c to the live commits unless a layer covers it or it is listed already.
 * Returns -1, setting *reason, when c cannot be read or would exceed the limit.
 */
static int ancestry_live_add_commit(struct repository *r,
				    const struct commit_graph_ancestry *top,
				    struct commit *c, kh_oid_pos_t *index,
				    struct commit_stack *commits,
				    uint32_t limit, const char **reason)
{
	uint32_t pos;
	khiter_t it;
	int added;

	if (is_null_oid(&c->object.oid) || repo_parse_commit(r, c)) {
		*reason = "unreadable";
		return -1;
	}
	if (ancestry_covers(top, c, &pos))
		return 0;
	/* A stored commit must not enter the live layer a second time. */
	if (ancestry_missed(r, top, c)) {
		*reason = "missed";
		return -1;
	}
	it = kh_put_oid_pos(index, c->object.oid, &added);
	if (!added)
		return 0;
	if (commits->nr >= limit) {
		*reason = "limit";
		return -1;
	}
	kh_value(index, it) = commits->nr;
	commit_stack_push(commits, c);
	return 0;
}

/*
 * The commits that `tips` reach and no layer of top covers, in an order that
 * lists parents first, with their parents' positions. Returns -1 when there
 * are more than commitGraph.ancestryLiveLimit of them.
 */
static int ancestry_live_load(struct repository *r,
			      const struct commit_graph_ancestry *top,
			      struct commit **tips, size_t n,
			      struct ancestry_write_context *ctx,
			      struct commit ***out, kh_oid_pos_t *index)
{
	struct commit_stack commits = COMMIT_STACK_INIT;
	struct commit **order;
	struct commit_list *list = NULL;
	size_t nr, parents_alloc = 0;
	uint32_t base = ancestry_total(top);
	int limit = 65536, ret = -1;

	repo_config_get_int(r, "commitgraph.ancestrylivelimit", &limit);
	if (limit <= 0)
		return -1;

	/* Collect the uncovered commits; each is indexed as it is found. */
	for (size_t i = 0; i < n; i++)
		if (ancestry_live_add_commit(r, top, tips[i], index, &commits,
					     limit, &ctx->live_reason))
			goto out;
	for (size_t i = 0; i < commits.nr; i++)
		for (struct commit_list *p = commits.items[i]->parents; p;
		     p = p->next)
			if (ancestry_live_add_commit(r, top, p->item, index,
						     &commits, limit,
						     &ctx->live_reason))
				goto out;

	/* Number the live commits parents first, after the covered ones. */
	nr = commits.nr;
	for (size_t i = nr; i--; )
		commit_list_insert(commits.items[i], &list);
	sort_in_topological_order(&list, REV_SORT_BY_COMMIT_DATE);
	list = commit_list_reverse(list);
	ALLOC_ARRAY(order, nr);
	for (size_t i = 0; list; i++) {
		order[i] = pop_commit(&list);
		kh_value(index, kh_get_oid_pos(index, order[i]->object.oid)) = i;
	}
	ALLOC_ARRAY(ctx->sorted, nr);
	ALLOC_ARRAY(ctx->parent_start, nr + 1);
	for (size_t i = 0; i < nr; i++) {
		ctx->sorted[i] = base + i;
		ctx->parent_start[i] = ctx->num_parent_pos;
		for (struct commit_list *p = order[i]->parents; p; p = p->next) {
			khiter_t it = kh_get_oid_pos(index, p->item->object.oid);
			uint32_t pos;

			if (it != kh_end(index))
				pos = base + kh_value(index, it);
			else if (!ancestry_covers(top, p->item, &pos))
				BUG("uncovered parent of a live commit");
			ALLOC_GROW(ctx->parent_pos, ctx->num_parent_pos + 1,
				   parents_alloc);
			ctx->parent_pos[ctx->num_parent_pos++] = pos;
		}
	}
	ctx->parent_start[nr] = ctx->num_parent_pos;
	ctx->num_commits = nr;
	*out = order;
	ret = 0;
out:
	commit_stack_clear(&commits);
	return ret;
}

/*
 * Build a live layer over top for the commits that `tips` reach and no layer
 * covers, as an append would, but in memory. Returns the new top, or NULL.
 * The layer links to top directly, so the base layer ID in its ABAS chunk
 * stays zero.
 */
struct commit_graph_ancestry *ancestry_build_live(
	struct repository *r, struct commit_graph_ancestry *top,
	struct commit **tips, size_t n)
{
	struct ancestry_write_context ctx = {
		.r = r,
		.g = r->objects->commit_graph,
		.live = 1,
		.base_store = top,
		.base_num_commits = ancestry_total(top),
		.build = ANCESTRY_BUILD_INIT,
	};
	struct commit_graph_ancestry *store = NULL;
	struct commit **commits = NULL;
	kh_oid_pos_t *index = kh_init_oid_pos();
	struct strbuf buf = STRBUF_INIT;
	enum ancestry_open_reason open_reason = ANCESTRY_OPEN_NONE;
	int ret;

	trace2_region_enter("ancestry", "live-build", r);
	ret = ancestry_live_load(r, top, tips, n, &ctx, &commits, index);
	if (!ret) {
		ctx.total = ctx.base_num_commits + ctx.num_commits;
		ret = ancestry_write_layer(&ctx);
	}
	if (!ret) {
		ancestry_write_chunks_to(&ctx, &buf);
		CALLOC_ARRAY(store, 1);
		if (parse_commit_graph_ancestry(r, (unsigned char *)buf.buf,
						buf.len, &ctx.g->oid, store,
						&open_reason)) {
			FREE_AND_NULL(store);
			ret = -1;
		}
	}
	if (store) {
		size_t len;

		store->live = 1;
		store->map = strbuf_detach(&buf, &len);
		store->map_size = len;
		store->base_store = top;
		store->live_commits = commits;
		store->live_pos = index;
		ancestry_set_base_chains(store);
		ctx.r->objects->commit_graph->ancestry = store;
		trace2_data_intmax("ancestry", r, "live-commits",
				   store->num_commits);
	} else {
		free(commits);
		kh_destroy_oid_pos(index);
		trace2_data_string("ancestry", r, "live-fallback",
				   ctx.live_reason ? ctx.live_reason :
				   ctx.fallback_reason ?
				   ancestry_write_reasons[ctx.fallback_reason].name :
				   open_reason ?
				   ancestry_open_reason_name(open_reason) :
				   "limit");
	}
	strbuf_release(&buf);
	ancestry_write_context_release(&ctx);
	trace2_region_leave("ancestry", "live-build", r);
	return store;
}

/*
 * Fold what the covered commit at pos reaches into v, recording raises in
 * merge_delta and sum. The walk stops at the first commit that v reaches, as
 * v reaches all of that commit's ancestors, too.
 */
static int ancestry_fold_bounded(const struct commit_graph_ancestry *store,
				 uint32_t pos, struct anchored_vec *v,
				 struct ancestry_vec *merge_delta,
				 uint64_t *sum, struct ancestry_cache *cache,
				 kh_base_vectors_t *base_vectors,
				 uint32_t *flattened)
{
	struct ancestry_gather g = { 0 };
	struct anchored_vec gathered = { 0 }, rest = { 0 };
	int ret = -1;

	switch (ancestry_gather(store, ancestry_walk_of(store, pos), cache,
				base_vectors, v, &g)) {
	case ANCESTRY_STOP_ROOT:
	case ANCESTRY_STOP_REACHED:
		break;
	case ANCESTRY_STOP_CACHED:
	case ANCESTRY_STOP_BASE_VECTOR:
	case ANCESTRY_STOP_CHECKPOINT:
		if (ancestry_reconstruct_anchored(store, g.at, cache,
						  base_vectors, flattened,
						  &rest))
			goto out;
		break;
	default:
		goto out;
	}
	/*
	 * Only an exact vector tells which commits it reaches, so fold the
	 * vector the walk stopped at before what the walk gathered.
	 */
	if (rest.anchor || rest.patch)
		anchored_max_into(v, &rest, merge_delta, sum);
	gathered.patch = ancestry_vec_coalesce_pairs(g.pairs, g.nr);
	anchored_max_into(v, &gathered, merge_delta, sum);
	ret = 0;
out:
	ancestry_vec_unref(gathered.patch);
	anchored_release(&rest);
	free(g.pairs);
	return ret;
}

/*
 * Reconstruct the vector of the covered commit at walk index w as a shared
 * anchor, a checkpoint's or an earlier result's, and the entries above it,
 * so that no wide vector is copied. Results are kept in `base_vectors`.
 */
static int ancestry_reconstruct_anchored(
	const struct commit_graph_ancestry *store, uint32_t w,
	struct ancestry_cache *cache, kh_base_vectors_t *base_vectors,
	uint32_t *flattened, struct anchored_vec *out)
{
	struct ancestry_gather g = { 0 };
	struct ancestry_vec *anchor = NULL, *above = NULL, *kept = NULL;
	uint32_t anchor_w = UINT32_MAX, anchor_chain = 0, anchor_pos = 0;
	struct ancestry_base_vector *e;
	khiter_t it;
	int added;

	memset(out, 0, sizeof(*out));
	switch (ancestry_gather(store, w, cache, base_vectors, NULL, &g)) {
	case ANCESTRY_STOP_ROOT:
		break;
	case ANCESTRY_STOP_BASE_VECTOR:
		e = &kh_value(base_vectors,
			      kh_get_base_vectors(base_vectors, g.at));
		anchor = ancestry_vec_ref(e->anchor);
		above = ancestry_vec_ref(e->patch);
		anchor_chain = e->anchor_chain;
		anchor_pos = e->anchor_pos;
		break;
	case ANCESTRY_STOP_CACHED:
		anchor = ancestry_vec_ref(ancestry_cache_get(cache, g.at));
		anchor_w = g.at;
		break;
	case ANCESTRY_STOP_CHECKPOINT:
		anchor_w = g.root_w;
		anchor = ancestry_vec_ref(ancestry_cache_get(cache, anchor_w));
		if (!anchor) {
			anchor = ancestry_store_load(g.root, g.root_end, NULL);
			if (!anchor)
				goto malformed;
			ancestry_cache_put(cache, anchor_w,
					   ancestry_vec_ref(anchor));
		}
		break;
	default:
		goto malformed;
	}
	if (anchor && anchor_w != UINT32_MAX) {
		if (!ancestry_walk_entry(store, anchor_w, &anchor_chain,
					 &anchor_pos, NULL))
			goto malformed;
	}

	/*
	 * The walk passed descendants of the anchor's commit only, so what it
	 * gathered, and an earlier result's patch, exceed the anchor.
	 */
	kept = ancestry_vec_coalesce_pairs(g.pairs, g.nr);
	if (above)
		ancestry_vec_max_into(kept, above, NULL, NULL);

	/*
	 * Every copy and fold of a vector with this many entries above its
	 * anchor would pay for all of them; flatten them here, once, into an
	 * anchor of this commit's own that later walks through it share.
	 */
	if (anchor && kept->nr > GRAPH_ANCESTRY_PATCH_CAP) {
		struct anchored_vec tmp = { anchor, kept };
		struct ancestry_vec *flat = anchored_materialize(&tmp);
		uint32_t chain, cpos;

		if (!ancestry_walk_entry(store, w, &chain, &cpos, NULL)) {
			ancestry_vec_unref(flat);
			goto malformed;
		}
		ancestry_vec_unref(anchor);
		ancestry_vec_unref(kept);
		anchor = flat;
		kept = ancestry_vec_new();
		anchor_chain = chain;
		anchor_pos = cpos;
		ancestry_cache_put(cache, w, ancestry_vec_ref(anchor));
		(*flattened)++;
	}

	it = kh_put_base_vectors(base_vectors, w, &added);
	if (added) {
		e = &kh_value(base_vectors, it);
		e->anchor = ancestry_vec_ref(anchor);
		e->patch = ancestry_vec_ref(kept);
		e->anchor_chain = anchor_chain;
		e->anchor_pos = anchor_pos;
	}
	out->anchor = anchor;
	out->patch = ancestry_vec_dup(kept);
	out->anchor_chain = anchor_chain;
	out->anchor_pos = anchor_pos;
	ancestry_vec_unref(kept);
	ancestry_vec_unref(above);
	free(g.pairs);
	return 0;

malformed:
	ancestry_vec_unref(kept);
	ancestry_vec_unref(anchor);
	ancestry_vec_unref(above);
	free(g.pairs);
	return -1;
}
