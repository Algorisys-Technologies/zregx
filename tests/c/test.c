/*
 * Calls every function in zregx.h and checks the results. Run with
 * `zig build test-c`. Exits non-zero if any check fails. C11 for
 * aligned_alloc; the header itself is C99 (examples/c builds as C99).
 *
 * Most tests use a counting allocator, so every handle and string freed is
 * checked against every byte allocated (a leak check without valgrind).
 * A fault-injecting run then fails each allocation of a compile in turn to
 * check that out-of-memory returns an error code and leaks nothing.
 */
#include "zregx.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__unix__) || defined(__APPLE__)
#include <pthread.h>
#define HAVE_PTHREADS 1
#endif

static int failures = 0;
static int checks = 0;

#define CHECK(cond)                                                        \
    do {                                                                   \
        checks++;                                                          \
        if (!(cond)) {                                                     \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__,         \
                    __LINE__, #cond);                                      \
            failures++;                                                    \
        }                                                                  \
    } while (0)

#define S(lit) (lit), (sizeof(lit) - 1)

/* ---- Counting / failing allocator ------------------------------------- */

typedef struct counter {
    long live_blocks;
    long live_bytes;
    long total_allocs;
    long fail_at; /* fail the n-th allocation (1-based); 0 = never */
} counter;

static void *count_alloc(void *ctx, size_t size, size_t alignment) {
    counter *c = (counter *)ctx;
    void *p;
    c->total_allocs++;
    if (c->fail_at != 0 && c->total_allocs == c->fail_at) return NULL;
    if (alignment < sizeof(void *)) alignment = sizeof(void *);
    /* aligned_alloc needs size to be a multiple of alignment. */
    p = aligned_alloc(alignment, (size + alignment - 1) / alignment * alignment);
    if (p == NULL) return NULL;
    c->live_blocks++;
    c->live_bytes += (long)size;
    return p;
}

static void count_free(void *ctx, void *ptr, size_t size, size_t alignment) {
    counter *c = (counter *)ctx;
    (void)alignment;
    c->live_blocks--;
    c->live_bytes -= (long)size;
    free(ptr);
}

/* ---- Tests ------------------------------------------------------------ */

static void test_compile_errors(void) {
    zregx_regex *re = (zregx_regex *)1;
    zregx_error err;

    CHECK(zregx_compile(S("a(b"), ZREGX_DEFAULT_FLAGS, NULL, &re, &err) ==
          ZREGX_ERR_INVALID_PATTERN);
    CHECK(re == NULL);
    CHECK(err.code == ZREGX_ERR_INVALID_PATTERN);
    CHECK(strcmp(err.message, "unclosed group") == 0);
    CHECK(err.message_len == strlen(err.message));
    CHECK(err.span_start == 1 && err.span_end == 2);

    /* Backreferences would break the linear-time guarantee. */
    CHECK(zregx_compile(S("(a)\\1"), ZREGX_DEFAULT_FLAGS, NULL, &re, &err) ==
          ZREGX_ERR_INVALID_PATTERN);
    CHECK(strstr(err.message, "backreferences") != NULL);
    CHECK(err.span_start == 3);

    /* Unknown flag bits, NULL out, NULL pattern with a length, half an
     * allocator. */
    CHECK(zregx_compile(S("a"), 1u << 30, NULL, &re, &err) ==
          ZREGX_ERR_INVALID_ARGUMENT);
    CHECK(strcmp(err.message, "invalid argument") == 0);
    CHECK(zregx_compile(S("a"), 0, NULL, NULL, NULL) ==
          ZREGX_ERR_INVALID_ARGUMENT);
    CHECK(zregx_compile(NULL, 3, 0, NULL, &re, NULL) ==
          ZREGX_ERR_INVALID_ARGUMENT);
    {
        zregx_allocator half = {NULL, count_alloc, NULL};
        CHECK(zregx_compile(S("a"), 0, &half, &re, NULL) ==
              ZREGX_ERR_INVALID_ARGUMENT);
    }

    /* The size limit is an error, not a crash. */
    CHECK(zregx_compile(S("\\w{1000}{1000}"), ZREGX_DEFAULT_FLAGS, NULL, &re,
                        &err) == ZREGX_ERR_PATTERN_TOO_BIG);
    CHECK(re == NULL);

    /* Empty pattern with a NULL pointer is fine. */
    CHECK(zregx_compile(NULL, 0, ZREGX_DEFAULT_FLAGS, NULL, &re, &err) ==
          ZREGX_OK);
    CHECK(err.code == ZREGX_OK);
    zregx_free(re);

    CHECK(strcmp(zregx_status_message(ZREGX_ERR_OUT_OF_MEMORY),
                 "out of memory") == 0);
    CHECK(strcmp(zregx_status_message(42), "unknown error") == 0);
}

static void test_search(const zregx_allocator *a) {
    zregx_regex *re = NULL, *other = NULL;
    zregx_cache *cache = NULL, *other_cache = NULL;
    size_t s = 99, e = 99;
    const char hay[] = "Sherlock Holmes and holmes";

    CHECK(zregx_compile(S("[Hh]olmes"), ZREGX_DEFAULT_FLAGS, a, &re, NULL) ==
          ZREGX_OK);
    CHECK(zregx_cache_new(re, &cache) == ZREGX_OK);

    CHECK(zregx_is_match(re, cache, S("Holmes")) == 1);
    CHECK(zregx_is_match(re, cache, S("Watson")) == 0);
    CHECK(zregx_is_match(re, cache, NULL, 0) == 0);

    CHECK(zregx_find(re, cache, S(hay), &s, &e) == 1);
    CHECK(s == 9 && e == 15);
    CHECK(zregx_find(re, cache, S(hay), NULL, NULL) == 1);
    CHECK(zregx_find_at(re, cache, S(hay), 15, &s, &e) == 1);
    CHECK(s == 20 && e == 26);
    CHECK(zregx_find_at(re, cache, S(hay), 26, &s, &e) == 0);
    CHECK(zregx_find_at(re, cache, S(hay), 27, &s, &e) ==
          ZREGX_ERR_INVALID_ARGUMENT);

    /* Bad handles return an error instead of crashing. */
    CHECK(zregx_is_match(NULL, cache, S("x")) == ZREGX_ERR_INVALID_ARGUMENT);
    CHECK(zregx_is_match(re, NULL, S("x")) == ZREGX_ERR_INVALID_ARGUMENT);
    CHECK(zregx_find(re, cache, NULL, 5, &s, &e) == ZREGX_ERR_INVALID_ARGUMENT);

    /* A cache from another regex is refused. */
    CHECK(zregx_compile(S("x"), ZREGX_DEFAULT_FLAGS, a, &other, NULL) ==
          ZREGX_OK);
    CHECK(zregx_cache_new(other, &other_cache) == ZREGX_OK);
    CHECK(zregx_is_match(re, other_cache, S("Holmes")) ==
          ZREGX_ERR_INVALID_ARGUMENT);
    {
        zregx_cache *none = (zregx_cache *)1;
        CHECK(zregx_cache_new(NULL, &none) == ZREGX_ERR_INVALID_ARGUMENT);
        CHECK(none == NULL);
    }
    zregx_cache_free(cache);
    cache = NULL;
    CHECK(zregx_cache_new(other, &cache) == ZREGX_OK);
    zregx_cache_free(cache);
    zregx_cache_free(NULL);

    /* `at` keeps the context before it: \b sees the 'x' before offset 1. */
    {
        zregx_regex *wb = NULL;
        zregx_cache *wc = NULL;
        CHECK(zregx_compile(S("\\bfoo"), ZREGX_DEFAULT_FLAGS, a, &wb, NULL) ==
              ZREGX_OK);
        CHECK(zregx_cache_new(wb, &wc) == ZREGX_OK);
        CHECK(zregx_find_at(wb, wc, S("xfoo foo"), 1, &s, &e) == 1);
        CHECK(s == 5 && e == 8);
        zregx_cache_free(wc);
        zregx_free(wb);
    }

    /* Haystacks may contain NUL bytes. */
    {
        zregx_regex *nul = NULL;
        zregx_cache *nc = NULL;
        CHECK(zregx_compile(S("b\\x00c"), ZREGX_DEFAULT_FLAGS, a, &nul, NULL) ==
              ZREGX_OK);
        CHECK(zregx_cache_new(nul, &nc) == ZREGX_OK);
        CHECK(zregx_find(nul, nc, "ab\0cd", 5, &s, &e) == 1);
        CHECK(s == 1 && e == 4);
        zregx_cache_free(nc);
        zregx_free(nul);
    }

    zregx_cache_free(other_cache);
    zregx_free(other);
    zregx_free(re);
    zregx_free(NULL);
}

static void test_flags(const zregx_allocator *a) {
    zregx_regex *re = NULL;
    zregx_cache *c = NULL;
    size_t s = 0, e = 0;

    CHECK(zregx_compile(S("holmes"),
                        ZREGX_DEFAULT_FLAGS | ZREGX_FLAG_CASE_INSENSITIVE, a,
                        &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_is_match(re, c, S("HOLMES")) == 1);
    zregx_cache_free(c);
    zregx_free(re);

    CHECK(zregx_compile(S("^b$"), ZREGX_DEFAULT_FLAGS | ZREGX_FLAG_MULTI_LINE,
                        a, &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_find(re, c, S("a\nb\nc"), &s, &e) == 1 && s == 2 && e == 3);
    zregx_cache_free(c);
    zregx_free(re);

    CHECK(zregx_compile(S("a.c"),
                        ZREGX_DEFAULT_FLAGS | ZREGX_FLAG_DOT_MATCHES_NEW_LINE,
                        a, &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_is_match(re, c, S("a\nc")) == 1);
    zregx_cache_free(c);
    zregx_free(re);

    CHECK(zregx_compile(S("a b c # comment"),
                        ZREGX_DEFAULT_FLAGS | ZREGX_FLAG_IGNORE_WHITESPACE, a,
                        &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_find(re, c, S("xabc"), &s, &e) == 1 && s == 1 && e == 4);
    zregx_cache_free(c);
    zregx_free(re);

    CHECK(zregx_compile(S("a+"), ZREGX_DEFAULT_FLAGS | ZREGX_FLAG_SWAP_GREED,
                        a, &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_find(re, c, S("aaa"), &s, &e) == 1 && s == 0 && e == 1);
    zregx_cache_free(c);
    zregx_free(re);

    CHECK(zregx_compile(S("^b$"),
                        ZREGX_DEFAULT_FLAGS | ZREGX_FLAG_MULTI_LINE |
                            ZREGX_FLAG_CRLF,
                        a, &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_find(re, c, S("a\r\nb\r\nc"), &s, &e) == 1 && s == 3 && e == 4);
    zregx_cache_free(c);
    zregx_free(re);

    /* Unicode: \w matches 'é' (2 bytes) only with ZREGX_FLAG_UNICODE. */
    CHECK(zregx_compile(S("\\w+"), ZREGX_DEFAULT_FLAGS, a, &re, NULL) ==
          ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_find(re, c, S("caf\xc3\xa9!"), &s, &e) == 1 && e == 5);
    zregx_cache_free(c);
    zregx_free(re);
    CHECK(zregx_compile(S("\\w+"), 0, a, &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_find(re, c, S("caf\xc3\xa9!"), &s, &e) == 1 && e == 3);
    zregx_cache_free(c);
    zregx_free(re);

    /* Without ZREGX_FLAG_UTF8, (?-u:\xFF) may match a byte that is not
     * UTF-8; with it, that pattern is rejected. */
    CHECK(zregx_compile(S("(?-u:\\xFF)"), ZREGX_DEFAULT_FLAGS, a, &re, NULL) ==
          ZREGX_ERR_INVALID_PATTERN);
    CHECK(zregx_compile(S("(?-u:\\xFF)"), ZREGX_FLAG_UNICODE, a, &re, NULL) ==
          ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    CHECK(zregx_find(re, c, S("ab\xff"), &s, &e) == 1 && s == 2 && e == 3);
    zregx_cache_free(c);
    zregx_free(re);
}

static void test_iteration(const zregx_allocator *a) {
    /* `a*` on "baaab": the documented loop must give the same matches as
     * the Rust/Zig iterators: [0,0) [1,4) [5,5). The empty match at 4,
     * right where [1,4) ended, is skipped. */
    zregx_regex *re = NULL;
    zregx_cache *c = NULL;
    const char hay[] = "baaab";
    size_t len = sizeof(hay) - 1, at = 0, s, e;
    size_t got[8][2];
    size_t n = 0;
    int have_prev = 0;
    size_t prev_end = 0;

    CHECK(zregx_compile(S("a*"), ZREGX_DEFAULT_FLAGS, a, &re, NULL) ==
          ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);
    while (n < 8 && zregx_find_at(re, c, hay, len, at, &s, &e) == 1) {
        if (s == e && have_prev && e == prev_end) {
            if (e == len) break;
            if (zregx_find_at(re, c, hay, len, e + 1, &s, &e) != 1) break;
        }
        got[n][0] = s;
        got[n][1] = e;
        n++;
        at = e;
        prev_end = e;
        have_prev = 1;
    }
    CHECK(n == 3);
    CHECK(got[0][0] == 0 && got[0][1] == 0);
    CHECK(got[1][0] == 1 && got[1][1] == 4);
    CHECK(got[2][0] == 5 && got[2][1] == 5);
    zregx_cache_free(c);
    zregx_free(re);
}

static void test_captures(const zregx_allocator *a) {
    zregx_regex *re = NULL;
    zregx_cache *c = NULL;
    zregx_span g[5];
    const char *name;
    size_t name_len;
    const char hay[] = "on 2024-05 and 1999-12-31";

    CHECK(zregx_compile(S("(?P<year>\\d{4})-(\\d{2})(?:-(?P<day>\\d{2}))?"),
                        ZREGX_DEFAULT_FLAGS, a, &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);

    CHECK(zregx_group_count(re) == 4);
    CHECK(zregx_group_count(NULL) == 0);
    CHECK(zregx_group_index(re, S("year")) == 1);
    CHECK(zregx_group_index(re, S("day")) == 3);
    CHECK(zregx_group_index(re, S("month")) == ZREGX_NOT_FOUND);
    CHECK(zregx_group_index(NULL, S("year")) == ZREGX_ERR_INVALID_ARGUMENT);
    CHECK(zregx_group_name(re, 1, &name, &name_len) == 1);
    CHECK(name_len == 4 && memcmp(name, "year", 4) == 0);
    CHECK(zregx_group_name(re, 2, &name, &name_len) == 0);
    CHECK(name == NULL && name_len == 0);
    CHECK(zregx_group_name(re, 0, NULL, NULL) == 0);
    CHECK(zregx_group_name(re, 4, &name, &name_len) ==
          ZREGX_ERR_INVALID_ARGUMENT);

    /* g has room for one more group than the regex has. */
    CHECK(zregx_captures(re, c, S(hay), g, 5) == 1);
    CHECK(g[0].start == 3 && g[0].end == 10);
    CHECK(g[1].start == 3 && g[1].end == 7);
    CHECK(g[2].start == 8 && g[2].end == 10);
    CHECK(g[3].start == ZREGX_NO_SPAN && g[3].end == ZREGX_NO_SPAN);
    CHECK(g[4].start == ZREGX_NO_SPAN);

    CHECK(zregx_captures_at(re, c, S(hay), g[0].end, g, 4) == 1);
    CHECK(g[0].start == 15 && g[0].end == 25);
    CHECK(g[3].start == 23 && g[3].end == 25);

    /* Fewer slots than groups is fine; zero slots just reports a match. */
    CHECK(zregx_captures(re, c, S(hay), g, 1) == 1 && g[0].start == 3);
    CHECK(zregx_captures(re, c, S(hay), NULL, 0) == 1);
    CHECK(zregx_captures(re, c, S(hay), NULL, 2) ==
          ZREGX_ERR_INVALID_ARGUMENT);

    CHECK(zregx_captures(re, c, S("no dates"), g, 4) == 0);
    CHECK(g[0].start == ZREGX_NO_SPAN && g[1].end == ZREGX_NO_SPAN);
    CHECK(zregx_captures_at(re, c, S(hay), 100, g, 4) ==
          ZREGX_ERR_INVALID_ARGUMENT);

    zregx_cache_free(c);
    zregx_free(re);
}

static void test_replace(const zregx_allocator *a) {
    zregx_regex *re = NULL;
    zregx_cache *c = NULL;
    char *out = NULL;
    size_t out_len = 0;
    const char hay[] = "2024-05 and 1999-12";

    CHECK(zregx_compile(S("(?P<y>\\d{4})-(\\d{2})"), ZREGX_DEFAULT_FLAGS, a,
                        &re, NULL) == ZREGX_OK);
    CHECK(zregx_cache_new(re, &c) == ZREGX_OK);

    CHECK(zregx_replace_all(re, c, S(hay), S("$2/${y} $$"), &out, &out_len) ==
          ZREGX_OK);
    CHECK(out_len == strlen("05/2024 $ and 12/1999 $"));
    CHECK(strcmp(out, "05/2024 $ and 12/1999 $") == 0);
    zregx_string_free(re, out, out_len);

    /* No match: a copy of the haystack. Empty result: still a string. */
    CHECK(zregx_replace_all(re, c, S("none"), S("x"), &out, &out_len) ==
          ZREGX_OK);
    CHECK(out_len == 4 && strcmp(out, "none") == 0);
    zregx_string_free(re, out, out_len);
    CHECK(zregx_replace_all(re, c, S("2024-05"), NULL, 0, &out, &out_len) ==
          ZREGX_OK);
    CHECK(out_len == 0 && out != NULL && out[0] == '\0');
    zregx_string_free(re, out, out_len);
    zregx_string_free(re, NULL, 0);

    CHECK(zregx_replace_all(re, c, S(hay), S("x"), NULL, &out_len) ==
          ZREGX_ERR_INVALID_ARGUMENT);

    zregx_cache_free(c);
    zregx_free(re);
}

static void test_set(const zregx_allocator *a) {
    const char *pats[] = {"\\w+", "\\d+", "Holmes", "^Z"};
    size_t lens[4];
    zregx_set *set = NULL;
    zregx_cache *c = NULL;
    zregx_regex *re = NULL;
    zregx_error err;
    uint8_t m[6];
    int i;

    for (i = 0; i < 4; i++) lens[i] = strlen(pats[i]);
    CHECK(zregx_set_compile(pats, lens, 4, ZREGX_DEFAULT_FLAGS, a, &set,
                            &err) == ZREGX_OK);
    CHECK(zregx_set_len(set) == 4);
    CHECK(zregx_set_len(NULL) == 0);
    CHECK(zregx_set_cache_new(set, &c) == ZREGX_OK);

    CHECK(zregx_set_is_match(set, c, S("Sherlock Holmes")) == 1);
    CHECK(zregx_set_is_match(set, c, S("!!")) == 0);

    memset(m, 7, sizeof m);
    CHECK(zregx_set_matches(set, c, S("Sherlock Holmes 221"), m, 6) == 3);
    CHECK(m[0] == 1 && m[1] == 1 && m[2] == 1 && m[3] == 0);
    CHECK(m[4] == 0 && m[5] == 0); /* past the set: 0 */
    CHECK(zregx_set_matches(set, c, S("Zebra"), m, 4) == 2);
    CHECK(m[0] == 1 && m[1] == 0 && m[2] == 0 && m[3] == 1);
    CHECK(zregx_set_matches(set, c, S("Zebra"), NULL, 0) == 2);
    CHECK(zregx_set_matches(set, c, S("Zebra"), NULL, 1) ==
          ZREGX_ERR_INVALID_ARGUMENT);

    /* A regex cache is not a set cache, and vice versa. */
    CHECK(zregx_compile(S("a"), ZREGX_DEFAULT_FLAGS, a, &re, NULL) == ZREGX_OK);
    {
        zregx_cache *rc = NULL;
        CHECK(zregx_cache_new(re, &rc) == ZREGX_OK);
        CHECK(zregx_set_is_match(set, rc, S("a")) ==
              ZREGX_ERR_INVALID_ARGUMENT);
        CHECK(zregx_is_match(re, c, S("a")) == ZREGX_ERR_INVALID_ARGUMENT);
        zregx_cache_free(rc);
    }
    zregx_free(re);
    zregx_cache_free(c);
    zregx_set_free(set);
    zregx_set_free(NULL);

    /* The bad pattern's index comes back in the error. */
    pats[2] = "(oops";
    lens[2] = strlen(pats[2]);
    set = (zregx_set *)1;
    CHECK(zregx_set_compile(pats, lens, 4, ZREGX_DEFAULT_FLAGS, a, &set,
                            &err) == ZREGX_ERR_INVALID_PATTERN);
    CHECK(set == NULL);
    CHECK(err.pattern_index == 2);
    CHECK(strcmp(err.message, "unclosed group") == 0);
    CHECK(zregx_set_compile(NULL, NULL, 2, 0, a, &set, &err) ==
          ZREGX_ERR_INVALID_ARGUMENT);

    /* An empty set matches nothing. */
    CHECK(zregx_set_compile(NULL, NULL, 0, ZREGX_DEFAULT_FLAGS, a, &set,
                            &err) == ZREGX_OK);
    CHECK(zregx_set_cache_new(set, &c) == ZREGX_OK);
    CHECK(zregx_set_is_match(set, c, S("anything")) == 0);
    CHECK(zregx_set_matches(set, c, S("anything"), m, 1) == 0 && m[0] == 0);
    zregx_cache_free(c);
    zregx_set_free(set);
}

/* Fail each allocation of a compile in turn, for a regex and for a set.
 * Each run must return ZREGX_ERR_OUT_OF_MEMORY or succeed, and leave
 * nothing allocated.
 *
 * TODO: also fault-inject zregx_cache_new and searches. Today the engine
 * caches leak or double-free when an allocation fails part-way, and the
 * lazy DFA can panic when growing its cache fails mid-search. */
static int compile_with_failure(long fail_at, int set, counter *ctr) {
    zregx_allocator a;
    int rc;
    a.ctx = ctr;
    a.alloc = count_alloc;
    a.free = count_free;
    ctr->fail_at = fail_at;
    if (!set) {
        zregx_regex *re = NULL;
        rc = zregx_compile(S("(\\w+)@(\\w+)\\.com|[0-9]{2,4}"),
                           ZREGX_DEFAULT_FLAGS, &a, &re, NULL);
        CHECK((rc == ZREGX_OK) == (re != NULL));
        zregx_free(re);
    } else {
        const char *pats[] = {"foo\\d+", "(?i)bar|baz", "\\bqux\\b"};
        size_t lens[3];
        zregx_set *s = NULL;
        int i;
        for (i = 0; i < 3; i++) lens[i] = strlen(pats[i]);
        rc = zregx_set_compile(pats, lens, 3, ZREGX_DEFAULT_FLAGS, &a, &s,
                               NULL);
        CHECK((rc == ZREGX_OK) == (s != NULL));
        zregx_set_free(s);
    }
    return rc;
}

static void test_out_of_memory(void) {
    int set;
    for (set = 0; set < 2; set++) {
        long n;
        int saw_oom = 0, saw_ok = 0;
        for (n = 1; n < 100000; n++) {
            counter ctr = {0, 0, 0, 0};
            int rc = compile_with_failure(n, set, &ctr);
            CHECK(rc == ZREGX_OK || rc == ZREGX_ERR_OUT_OF_MEMORY);
            if (rc == ZREGX_ERR_OUT_OF_MEMORY) saw_oom = 1;
            if (ctr.live_blocks != 0 || ctr.live_bytes != 0) {
                fprintf(stderr, "%s leak after failing allocation %ld\n",
                        set ? "set" : "regex", n);
                failures++;
                break;
            }
            /* Done once a compile finished without reaching fail_at. */
            if (rc == ZREGX_OK && ctr.total_allocs < n) {
                saw_ok = 1;
                break;
            }
        }
        CHECK(saw_oom && saw_ok);
        printf("  out-of-memory: %s compile failed at each of %ld "
               "allocations in turn, no leaks\n",
               set ? "set" : "regex", n - 1);
    }
}

#ifdef HAVE_PTHREADS
/* One regex and one set shared by several threads, each with its own
 * cache, while every thread also compiles and frees its own regexes on the
 * default heap. Results must match the single-threaded answers. */
#define THREADS 8
#define ROUNDS 200

static const zregx_regex *shared_re;
static const zregx_set *shared_set;

static void *worker(void *arg) {
    long *bad = (long *)arg;
    zregx_cache *c = NULL, *sc = NULL;
    const char hay[] = "x 2024-05-17 y bob@example.com";
    int r;
    if (zregx_cache_new(shared_re, &c) != ZREGX_OK ||
        zregx_set_cache_new(shared_set, &sc) != ZREGX_OK) {
        (*bad)++;
        return NULL;
    }
    for (r = 0; r < ROUNDS; r++) {
        zregx_regex *mine = NULL;
        zregx_cache *mc = NULL;
        zregx_span g[4];
        uint8_t m[2];
        size_t s, e;
        if (zregx_captures(shared_re, c, S(hay), g, 4) != 1 ||
            g[1].start != 2 || g[3].end != 12)
            (*bad)++;
        if (zregx_set_matches(shared_set, sc, S(hay), m, 2) != 2) (*bad)++;
        if (zregx_compile(S("[a-z]+@[a-z]+\\.com"), ZREGX_DEFAULT_FLAGS, NULL,
                          &mine, NULL) != ZREGX_OK ||
            zregx_cache_new(mine, &mc) != ZREGX_OK ||
            zregx_find(mine, mc, S(hay), &s, &e) != 1 || s != 15 || e != 30)
            (*bad)++;
        zregx_cache_free(mc);
        zregx_free(mine);
    }
    zregx_cache_free(sc);
    zregx_cache_free(c);
    return NULL;
}

static void test_threads(void) {
    zregx_regex *re = NULL;
    zregx_set *set = NULL;
    const char *pats[] = {"\\d{4}", "@"};
    size_t lens[] = {5, 1};
    pthread_t t[THREADS];
    long bad[THREADS];
    int i;
    long total = 0;

    CHECK(zregx_compile(S("(\\d{4})-(\\d{2})-(\\d{2})"), ZREGX_DEFAULT_FLAGS,
                        NULL, &re, NULL) == ZREGX_OK);
    CHECK(zregx_set_compile(pats, lens, 2, ZREGX_DEFAULT_FLAGS, NULL, &set,
                            NULL) == ZREGX_OK);
    shared_re = re;
    shared_set = set;
    for (i = 0; i < THREADS; i++) {
        bad[i] = 0;
        CHECK(pthread_create(&t[i], NULL, worker, &bad[i]) == 0);
    }
    for (i = 0; i < THREADS; i++) {
        pthread_join(t[i], NULL);
        total += bad[i];
    }
    CHECK(total == 0);
    printf("  threads: %d threads x %d rounds on one shared regex and set\n",
           THREADS, ROUNDS);
    zregx_set_free(set);
    zregx_free(re);
}
#endif

int main(void) {
    counter ctr = {0, 0, 0, 0};
    zregx_allocator counting = {&ctr, count_alloc, count_free};

    test_compile_errors();

    /* Default allocator, then the counting one. */
    test_search(NULL);
    test_flags(NULL);
    test_iteration(NULL);
    test_captures(NULL);
    test_replace(NULL);
    test_set(NULL);

    test_search(&counting);
    test_flags(&counting);
    test_iteration(&counting);
    test_captures(&counting);
    test_replace(&counting);
    test_set(&counting);
    printf("  counting allocator: %ld allocations, %ld blocks / %ld bytes "
           "still live\n",
           ctr.total_allocs, ctr.live_blocks, ctr.live_bytes);
    CHECK(ctr.total_allocs > 0);
    CHECK(ctr.live_blocks == 0 && ctr.live_bytes == 0);

    test_out_of_memory();
#ifdef HAVE_PTHREADS
    test_threads();
#endif

    if (failures != 0) {
        fprintf(stderr, "zregx C API: %d of %d checks failed\n", failures,
                checks);
        return 1;
    }
    printf("zregx C API: all %d checks passed\n", checks);
    return 0;
}
