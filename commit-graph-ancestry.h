#ifndef COMMIT_GRAPH_ANCESTRY_H
#define COMMIT_GRAPH_ANCESTRY_H

#include "commit-graph.h"

struct ahead_behind_count;
struct ancestry_probe;
struct commit;
struct commit_graph_ancestry;
struct commit_list;
struct repository;

/*
 * The commit-graph ancestry store answers ancestor counts, ahead-behind, merge
 * bases, and whether commits are reachable from others (as for --merged)
 * without walking history. It is written along with the commit graph, and
 * keyed to its layers' checksums. See
 * Documentation/gitformat-commit-graph-ancestry.adoc for the format.
 */

/*
 * Whether reads may use the ancestry store: commitGraph.readAncestry is set,
 * and the commit graph has generation numbers. Hooks check this before they
 * allocate anything for the store.
 */
int commit_graph_ancestry_enabled(struct repository *r);

/*
 * Whether the ancestry store is configured for writing but cannot serve
 * readers, so that the next commit graph write should rebuild it.
 */
int commit_graph_ancestry_stale(struct repository *r);

/* Verify the ancestry store of g, reporting each problem via error(). */
int verify_commit_graph_ancestry(struct repository *r, struct commit_graph *g,
				 int flags);

/* Whether a layer of g that lives in source has an ancestry store. */
int commit_graph_has_ancestry(struct commit_graph *g,
			      struct odb_source *source);

/*
 * Write the ancestry store after a commit graph write, if asked to or if
 * `keep` says that the graph before the write had stores.
 */
void write_commit_graph_ancestry(struct odb_source *source,
				 enum commit_graph_write_flags flags, int keep);

void free_commit_graph_ancestry(struct commit_graph_ancestry *store);

/*
 * Ahead-behind for a batch of pairs, as ahead_behind() computes it: fills
 * counts[] and returns 0, or returns -1 when the store cannot answer every
 * pair.
 */
int commit_graph_ancestry_ahead_behind(struct repository *r,
				       struct commit **commits,
				       struct ahead_behind_count *counts,
				       size_t counts_nr);

/*
 * The merge bases of a and b, newest first by committer date and ties in
 * object ID order. Returns -1 when the store cannot answer.
 */
int commit_graph_ancestry_merge_bases(struct repository *r, struct commit *a,
				      struct commit *b,
				      struct commit_list **out);

/*
 * The number of commits reachable from c, or with the symmetric variant the
 * numbers reachable from only left and only right. Return -1 when the store
 * cannot answer.
 */
int commit_graph_ancestry_count(struct repository *r, struct commit *c,
				uint32_t *count);
int commit_graph_ancestry_count_symmetric(struct repository *r,
					  struct commit *left,
					  struct commit *right,
					  uint32_t *left_only,
					  uint32_t *right_only);

/*
 * Whether any of tips reaches c, or -1 when the store cannot answer. Stops at
 * the first tip that reaches c, without reconstructing any tip's vector.
 */
int commit_graph_ancestry_reaches(struct repository *r,
				  struct commit **tips, size_t n,
				  struct commit *c);

/*
 * Whether commits are reachable from any of a set of tips, without a walk.
 * ancestry_probe_new() returns NULL and ancestry_probe_contains() -1 when the
 * store cannot answer. A live layer that the probe builds also covers the
 * commits in `also`, if it can, so that later queries in the process can use
 * it.
 */
struct ancestry_probe *ancestry_probe_new(struct repository *r,
					  struct commit_list *tips,
					  struct commit_list *also);
int ancestry_probe_contains(struct ancestry_probe *probe, struct commit *c);
void ancestry_probe_free(struct ancestry_probe *probe);

#endif /* COMMIT_GRAPH_ANCESTRY_H */
