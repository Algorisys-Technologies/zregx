/*
 * Using zregx from C: compile, iterate over matches with captures, replace.
 *
 *   zig build example-c
 *
 * or, by hand, after `zig build lib -Doptimize=ReleaseFast`:
 *
 *   cc -std=c99 examples/c/example.c -Izig-out/include -Lzig-out/lib \
 *      -lzregx -o example && LD_LIBRARY_PATH=zig-out/lib ./example
 */
#include <stdio.h>
#include <string.h>

#include "zregx.h"

int main(void) {
    const char *pattern = "(?P<user>[a-z]+)@(?P<host>[a-z]+)\\.com";
    const char *hay = "alice@example.com, bob@test.com and nobody";
    size_t len = strlen(hay);
    zregx_regex *re = NULL;
    zregx_cache *cache = NULL;
    zregx_error err;
    zregx_span groups[3];
    size_t at = 0, prev_end = 0;
    int have_prev = 0;
    int host;
    char *out = NULL;
    size_t out_len = 0;

    if (zregx_compile(pattern, strlen(pattern), ZREGX_DEFAULT_FLAGS, NULL, &re,
                      &err) != ZREGX_OK) {
        fprintf(stderr, "bad pattern at %zu..%zu: %s\n", err.span_start,
                err.span_end, err.message);
        return 1;
    }
    /* One cache per thread; the regex itself can be shared. */
    if (zregx_cache_new(re, &cache) != ZREGX_OK) {
        zregx_free(re);
        return 1;
    }

    host = zregx_group_index(re, "host", 4);

    /* Every match, with the empty-match rule from zregx_find_at's docs
     * (this pattern never matches empty, but the loop is general). */
    while (zregx_captures_at(re, cache, hay, len, at, groups, 3) == 1) {
        if (groups[0].start == groups[0].end && have_prev &&
            groups[0].end == prev_end) {
            if (groups[0].end == len) break;
            if (zregx_captures_at(re, cache, hay, len, groups[0].end + 1,
                                  groups, 3) != 1)
                break;
        }
        printf("match %zu..%zu user=%.*s host=%.*s\n", groups[0].start,
               groups[0].end, (int)(groups[1].end - groups[1].start),
               hay + groups[1].start,
               (int)(groups[host].end - groups[host].start),
               hay + groups[host].start);
        at = prev_end = groups[0].end;
        have_prev = 1;
    }

    if (zregx_replace_all(re, cache, hay, len, "${user} at $host", 16, &out,
                          &out_len) == ZREGX_OK) {
        printf("%s\n", out);
        zregx_string_free(re, out, out_len);
    }

    zregx_cache_free(cache);
    zregx_free(re);
    return 0;
}
