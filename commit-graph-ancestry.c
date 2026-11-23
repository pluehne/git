#include "git-compat-util.h"
#include "commit-graph-ancestry-internal.h"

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

	while (i < dst->nr && j < src->nr) {
		if (dst->key[i] < src->key[j]) {
			i++;
		} else if (dst->key[i] > src->key[j]) {
			ancestry_fold_raise(merge_delta, sum, src->key[j],
					    src->val[j], 0);
			extra++;
			j++;
		} else {
			if (src->val[j] > dst->val[i]) {
				ancestry_fold_raise(merge_delta, sum,
						    src->key[j], src->val[j],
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
