/*
 * zregx.h - C API for zregx, a linear-time regular expression library.
 *
 * Search time is O(m * n) for a pattern of size m and a haystack of n bytes,
 * whatever the pattern and input. Syntax follows Rust's `regex` crate.
 *
 * Conventions:
 *   - Handles are opaque. Free each with its own free function.
 *   - Strings are passed as a pointer and a length in bytes. They need not
 *     be NUL-terminated and may contain NUL bytes. A pointer may be NULL
 *     when its length is 0.
 *   - Offsets are byte offsets into the haystack.
 *   - Functions that can fail return a zregx_status: ZREGX_OK (0) or a
 *     negative error code. Search functions return 1 (match), 0 (no match)
 *     or a negative error code. Nothing aborts on bad arguments.
 *
 * Threads: a compiled zregx_regex / zregx_set is read-only and may be shared
 * by any number of threads. A zregx_cache holds per-search scratch memory
 * and must be used by one thread at a time: make one cache per thread.
 * A cache belongs to the regex (or set) that made it; using it with
 * another one returns ZREGX_ERR_INVALID_ARGUMENT.
 *
 * Memory: by default zregx uses its own thread-safe allocator (no libc
 * needed). Pass a zregx_allocator to compile to use your own heap; the
 * regex, its caches and its output strings then all use it.
 *
 * Licensed MIT OR Apache-2.0.
 */
#ifndef ZREGX_H
#define ZREGX_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- Status codes ------------------------------------------------------ */

typedef int zregx_status;

#define ZREGX_OK 0
/* The pattern is not valid. zregx_error has the message and span. */
#define ZREGX_ERR_INVALID_PATTERN (-1)
/* The compiled program would exceed the size limit (10 MiB). */
#define ZREGX_ERR_PATTERN_TOO_BIG (-2)
/* An allocation failed. Nothing was leaked; the call had no effect. */
#define ZREGX_ERR_OUT_OF_MEMORY (-3)
/* A NULL handle, an offset past the haystack, unknown flag bits, or a
 * cache used with a regex it was not made for. */
#define ZREGX_ERR_INVALID_ARGUMENT (-4)
/* zregx_group_index: no group has that name. */
#define ZREGX_NOT_FOUND (-5)

/* A static, NUL-terminated description of a status code. */
const char *zregx_status_message(zregx_status code);

/* ---- Compile flags ----------------------------------------------------- */

/* Each flag sets the default for the whole pattern; inline flags such as
 * (?i) or (?-u) still override it. */
#define ZREGX_FLAG_CASE_INSENSITIVE (1u << 0)   /* i */
#define ZREGX_FLAG_MULTI_LINE (1u << 1)         /* m: ^ and $ match at lines */
#define ZREGX_FLAG_DOT_MATCHES_NEW_LINE (1u << 2) /* s */
#define ZREGX_FLAG_SWAP_GREED (1u << 3)         /* U */
#define ZREGX_FLAG_IGNORE_WHITESPACE (1u << 4)  /* x */
/* u: Unicode-aware classes, \w, \b, . and case folding. */
#define ZREGX_FLAG_UNICODE (1u << 5)
/* Matches must be valid UTF-8 and never split a codepoint. Without it,
 * (?-u) classes may match any byte and the haystack may be arbitrary bytes. */
#define ZREGX_FLAG_UTF8 (1u << 6)
#define ZREGX_FLAG_CRLF (1u << 7)               /* R: \r\n is a line end */

/* What zregx's Zig API uses by default. */
#define ZREGX_DEFAULT_FLAGS (ZREGX_FLAG_UNICODE | ZREGX_FLAG_UTF8)

/* ---- Types ------------------------------------------------------------- */

typedef struct zregx_regex zregx_regex;
typedef struct zregx_set zregx_set;
typedef struct zregx_cache zregx_cache;

/* Filled in by the compile functions (pass NULL if you do not need it). */
typedef struct zregx_error {
    zregx_status code;
    /* Static, NUL-terminated; message_len excludes the NUL. Never free. */
    const char *message;
    size_t message_len;
    /* Byte span of the problem in the pattern (invalid patterns only). */
    size_t span_start;
    size_t span_end;
    /* Which pattern of a set was invalid. */
    size_t pattern_index;
} zregx_error;

/* A match or group position. Both fields are ZREGX_NO_SPAN for a group
 * that did not take part in the match. */
typedef struct zregx_span {
    size_t start;
    size_t end;
} zregx_span;

#define ZREGX_NO_SPAN ((size_t)-1)

/* Optional custom heap. alloc returns NULL on failure (zregx then returns
 * ZREGX_ERR_OUT_OF_MEMORY) and must return memory aligned to `alignment`
 * (a power of two, at most 16 in practice). free receives the same size
 * and alignment that alloc got. Both may be called from any thread that
 * uses the regex or its caches, so they must be thread-safe if you share
 * the regex. Both callbacks must be set. */
typedef struct zregx_allocator {
    void *ctx;
    void *(*alloc)(void *ctx, size_t size, size_t alignment);
    void (*free)(void *ctx, void *ptr, size_t size, size_t alignment);
} zregx_allocator;

/* ---- Regex ------------------------------------------------------------- */

/* Compile `pattern`. On success *out is a new regex; free it with
 * zregx_free. On failure *out is NULL and `err` (if not NULL) says why.
 * `allocator` may be NULL for the default heap; it is copied. */
zregx_status zregx_compile(const char *pattern, size_t pattern_len,
                           uint32_t flags, const zregx_allocator *allocator,
                           zregx_regex **out, zregx_error *err);

/* Free a regex. NULL is ignored. Free its caches and strings first. */
void zregx_free(zregx_regex *re);

/* Make scratch memory for searches with `re`. One per thread. */
zregx_status zregx_cache_new(const zregx_regex *re, zregx_cache **out);

/* Free a cache from zregx_cache_new or zregx_set_cache_new. NULL is
 * ignored. */
void zregx_cache_free(zregx_cache *cache);

/* 1 if `re` matches anywhere in the haystack, else 0. Can stop early, so
 * it is faster than zregx_find. */
int zregx_is_match(const zregx_regex *re, zregx_cache *cache,
                   const char *haystack, size_t len);

/* The leftmost-first match. Returns 1 and sets *start / *end (either may
 * be NULL), or 0 if there is no match. */
int zregx_find(const zregx_regex *re, zregx_cache *cache,
               const char *haystack, size_t len, size_t *start, size_t *end);

/* Like zregx_find, but only matches starting at or after `at` (at <= len).
 * The bytes before `at` still count for ^, \b and the like, so this is not
 * the same as searching haystack + at.
 *
 * Iterating over every match: start with at = 0; after a match [s, e),
 * continue at e. An empty match (s == e) needs care so the loop moves on
 * and gives the same results as the Zig and Rust iterators: if the match
 * is empty and e equals the end of the previous match, discard it; stop if
 * e == len, else search again at e + 1 (once) and use that result.
 * See examples/c/example.c for the loop. With ZREGX_FLAG_UTF8, e + 1 may
 * fall inside a codepoint; that is fine, zregx never reports a match that
 * splits one. */
int zregx_find_at(const zregx_regex *re, zregx_cache *cache,
                  const char *haystack, size_t len, size_t at,
                  size_t *start, size_t *end);

/* Number of capture groups, including group 0 (the whole match). */
size_t zregx_group_count(const zregx_regex *re);

/* Index of the group named `name`, or ZREGX_NOT_FOUND. */
int zregx_group_index(const zregx_regex *re, const char *name,
                      size_t name_len);

/* Name of group `index`: returns 1 and sets *name / *name_len (not
 * NUL-terminated; valid while `re` lives), 0 for an unnamed group, or
 * ZREGX_ERR_INVALID_ARGUMENT if index >= zregx_group_count(re). */
int zregx_group_name(const zregx_regex *re, size_t index, const char **name,
                     size_t *name_len);

/* The leftmost-first match and its groups. Fills groups[0 .. groups_len)
 * (group 0 is the whole match; groups past zregx_group_count and groups
 * that did not participate get ZREGX_NO_SPAN). Returns 1 on a match, 0 if
 * none (every span is then ZREGX_NO_SPAN). */
int zregx_captures(const zregx_regex *re, zregx_cache *cache,
                   const char *haystack, size_t len, zregx_span *groups,
                   size_t groups_len);

/* zregx_captures starting at `at`; see zregx_find_at for iteration. */
int zregx_captures_at(const zregx_regex *re, zregx_cache *cache,
                      const char *haystack, size_t len, size_t at,
                      zregx_span *groups, size_t groups_len);

/* Replace every non-overlapping match. In `replacement`, $1 / ${1} insert
 * group 1, $name / ${name} a named group and $$ a literal $. A bare name is
 * as long as possible: write ${1}a, not $1a. On success *out is a new
 * NUL-terminated string of *out_len bytes (plus the NUL); free it with
 * zregx_string_free before freeing `re`. */
zregx_status zregx_replace_all(const zregx_regex *re, zregx_cache *cache,
                               const char *haystack, size_t len,
                               const char *replacement, size_t replacement_len,
                               char **out, size_t *out_len);

/* Free a string from zregx_replace_all. `len` is its *out_len. */
void zregx_string_free(const zregx_regex *re, char *s, size_t len);

/* ---- Regex sets -------------------------------------------------------- */

/* Compile `count` patterns into one set that reports which of them match,
 * in a single scan. patterns[i] has pattern_lens[i] bytes and ID i. */
zregx_status zregx_set_compile(const char *const *patterns,
                               const size_t *pattern_lens, size_t count,
                               uint32_t flags,
                               const zregx_allocator *allocator,
                               zregx_set **out, zregx_error *err);

void zregx_set_free(zregx_set *set);

/* Number of patterns in the set. */
size_t zregx_set_len(const zregx_set *set);

/* Scratch memory for zregx_set_is_match / zregx_set_matches. Free it with
 * zregx_cache_free. One per thread. */
zregx_status zregx_set_cache_new(const zregx_set *set, zregx_cache **out);

/* 1 if any pattern matches, else 0. */
int zregx_set_is_match(const zregx_set *set, zregx_cache *cache,
                       const char *haystack, size_t len);

/* Sets matched[i] to 1 if pattern i matches anywhere in the haystack, else
 * 0, for i < matched_len. Returns how many patterns matched. */
int zregx_set_matches(const zregx_set *set, zregx_cache *cache,
                      const char *haystack, size_t len, uint8_t *matched,
                      size_t matched_len);

#ifdef __cplusplus
}
#endif

#endif /* ZREGX_H */
