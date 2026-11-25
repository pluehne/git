#ifndef COMMIT_GRAPH_ANCESTRY_H
#define COMMIT_GRAPH_ANCESTRY_H

#include "commit-graph.h"

struct commit_graph_ancestry;
struct repository;

/*
 * The commit-graph ancestry store answers merge-base queries without walking
 * history. It is written along with the commit graph, and keyed to its
 * layers' checksums. See
 * Documentation/gitformat-commit-graph-ancestry.adoc for the format.
 */

/* Verify the ancestry store of g, reporting each problem via error(). */
int verify_commit_graph_ancestry(struct repository *r, struct commit_graph *g,
				 int flags);

/* Write the ancestry store after a commit graph write, if asked to. */
void write_commit_graph_ancestry(struct odb_source *source,
				 enum commit_graph_write_flags flags);

void free_commit_graph_ancestry(struct commit_graph_ancestry *store);

#endif /* COMMIT_GRAPH_ANCESTRY_H */
