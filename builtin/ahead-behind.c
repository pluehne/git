#include "builtin.h"
#include "commit.h"
#include "commit-reach.h"
#include "config.h"
#include "environment.h"
#include "gettext.h"
#include "hash.h"
#include "khash.h"
#include "object-name.h"
#include "oid-array.h"
#include "oidmap.h"
#include "parse-options.h"
#include "revision.h"
#include "strbuf.h"
#include "string-list.h"

static const char * const ahead_behind_usage[] = {
	N_("git ahead-behind [--base=<base>] [--ignore-missing] [--contains]\n"
	   "                 (--stdin | [<base>..]<tip>...)"),
	NULL
};

struct tips_entry {
	struct oidmap_entry base;
	char *name;
	struct string_list tips;
};

static struct oid_array tips = OID_ARRAY_INIT;
static kh_oid_pos_t *tip_pos;
static struct string_list all_tips = STRING_LIST_INIT_DUP;
static struct oidmap base_to_tips = OIDMAP_INIT;
static struct ahead_behind_count *counts;
static size_t counts_nr, counts_alloc;

static struct commit *default_base = NULL;
static const char *base_ref = "HEAD";
static int ignore_missing = 0;

static struct commit *get_commit(struct repository *repo, const char *str)
{
	struct object_id oid;
	struct commit *c = NULL;

	if (!repo_get_oid_committish(repo, str, &oid)) {
		c = lookup_commit_reference(repo, &oid);
		if (c && repo_parse_commit(repo, c))
			c = NULL;
	}
	if (!c && !ignore_missing)
		die(_("bad revision '%s'"), str);
	return c;
}

/* The index of oid among the commits passed to ahead_behind(), added once. */
static size_t tip_index_of(const struct object_id *oid)
{
	int added;
	khiter_t it = kh_put_oid_pos(tip_pos, *oid, &added);

	if (added) {
		kh_value(tip_pos, it) = tips.nr;
		oid_array_append(&tips, oid);
	}
	return kh_value(tip_pos, it);
}

static void handle_arg(struct repository *repo, char *arg)
{
	struct commit *tip, *base;
	const char *base_name;
	char *dotdot;

	dotdot = strstr(arg, "..");
	if (dotdot) {
		*dotdot = '\0';
		base_name = arg;
		base = get_commit(repo, arg);
		arg = dotdot + 2;
	} else {
		if (!default_base)
			default_base = get_commit(repo, base_ref);
		base_name = base_ref;
		base = default_base;
	}
	tip = get_commit(repo, arg);

	if (tip && base) {
		size_t tip_index, base_index;
		struct tips_entry *entry = oidmap_get(&base_to_tips,
						      &base->object.oid);
		if (!entry) {
			CALLOC_ARRAY(entry, 1);
			oidcpy(&entry->base.oid, &base->object.oid);

			string_list_init_dup(&entry->tips);

			oidmap_put(&base_to_tips, entry);
		}

		if (entry->name && strcmp(entry->name, base_name))
			warning(_("base %s is also known as %s"),
				base_name, entry->name);
		free(entry->name);
		entry->name = xstrdup(base_name);

		string_list_append(&entry->tips, arg);

		string_list_append(&all_tips, arg);

		tip_index = tip_index_of(&tip->object.oid);
		base_index = tip_index_of(&base->object.oid);

		ALLOC_GROW(counts, counts_nr + 1, counts_alloc);
		counts[counts_nr].tip_index = tip_index;
		counts[counts_nr].base_index = base_index;
		counts_nr++;
	}
}

static int ahead_behind_contains(struct repository *repo)
{
	struct oidmap_iter iter;
	struct tips_entry *entry;
	oidmap_iter_init(&base_to_tips, &iter);
	while ((entry = oidmap_iter_next(&iter))) {
		struct commit_list *bases = NULL;
		struct commit **tips;
		struct commit *base = lookup_commit(repo, &entry->base.oid);

		commit_list_append(base, &bases);
		CALLOC_ARRAY(tips, entry->tips.nr);
		for (size_t i = 0; i < entry->tips.nr; i++)
			tips[i] = get_commit(repo, entry->tips.items[i].string);

		tips_reachable_from_bases(repo, bases, tips, entry->tips.nr,
					  UNINTERESTING);

		for (size_t i = 0; i < entry->tips.nr; i++) {
			if (tips[i]->object.flags & UNINTERESTING)
				printf("%s %s\n",
					entry->name,
					entry->tips.items[i].string);
		}

		clear_commit_marks_many(entry->tips.nr, tips, ALL_REV_FLAGS);
		commit_list_free(bases);
		free(tips);
	}

	return 0;
}

static int ahead_behind_pairs(struct repository *repo)
{
	size_t i;
	struct commit **commits;
	CALLOC_ARRAY(commits, tips.nr);

	for (size_t i = 0; i < tips.nr; i++)
		commits[i] = lookup_commit(repo, &tips.oid[i]);

	ahead_behind(repo, commits, tips.nr, counts, counts_nr);

	for (i = 0; i < all_tips.nr; i++) {
		printf("%s %u %u\n", all_tips.items[i].string,
		       counts[i].ahead, counts[i].behind);
	}
	free(commits);

	return 0;
}

int cmd_ahead_behind(int argc, const char **argv, const char *prefix UNUSED,
		     struct repository *repo)
{
	int from_stdin = 0;
	int contains = 0;
	int res;
	struct oidmap_iter iter;
	struct tips_entry *entry;

	struct option ahead_behind_opts[] = {
		OPT_STRING('b', "base", &base_ref, N_("base"),
			   N_("compare tips without a base of their own to <base>")),
		OPT_BOOL(0 , "stdin", &from_stdin, N_("read rev names from stdin")),
		OPT_BOOL(0 , "ignore-missing", &ignore_missing, N_("ignore missing objects")),
		OPT_BOOL(0 , "contains", &contains, N_("only list tips reachable from base")),
		OPT_END()
	};

	argc = parse_options(argc, argv, NULL, ahead_behind_opts,
			     ahead_behind_usage, 0);

	repo_config(repo, git_default_config, NULL);

	tip_pos = kh_init_oid_pos();

	if (from_stdin) {
		struct strbuf line = STRBUF_INIT;

		while (strbuf_getline(&line, stdin) != EOF) {
			if (!line.len)
				break;

			handle_arg(repo, line.buf);
		}

		strbuf_release(&line);
	} else {
		int i;

		for (i = 0; i < argc; ++i) {
			char *arg = xstrdup(argv[i]);
			handle_arg(repo, arg);
			free(arg);
		}
	}

	if (contains)
		res = ahead_behind_contains(repo);
	else
		res = ahead_behind_pairs(repo);

	string_list_clear(&all_tips, 0);
	oidmap_iter_init(&base_to_tips, &iter);
	while ((entry = oidmap_iter_next(&iter))) {
		string_list_clear(&entry->tips, 0);
		free(entry->name);
	}
	oidmap_clear(&base_to_tips, 1);
	oid_array_clear(&tips);
	kh_destroy_oid_pos(tip_pos);
	free(counts);

	return res;
}
