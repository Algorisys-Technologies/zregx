# Performance notes

Every search in zregx runs in O(m · n) time, for any pattern and any
input. That bound is the safety guarantee. In practice most searches run
much faster than it, because literal searches and DFAs do most of the
work. This page explains what makes a search fast or slow.

## Current numbers

`zig build bench` (ReleaseFast) on its generated 8 MiB corpus, best of 5
runs, on a shared x86-64 machine with AVX2. Measured 2026-12-05. Run it
yourself for numbers on your machine.

| Benchmark | Pattern | Matches | MB/s |
|---|---|---|---|
| literal, rare | `Sherlock Holmes` | 32 | 13,211 |
| literal, absent | `zebra` | 0 | 14,121 |
| literal alternation | `Sherlock\|Holmes\|Watson\|Irene\|Adler` | 78,495 | 1,845 |
| case-insensitive literal | `(?i)sherlock holmes` | 32 | 8,167 |
| prefix literal + class | `Lon[a-z]+` | 39,103 | 1,271 |
| suffix literal | `[a-z]+ing` | 156,361 | 248 |
| inner literal | `\w+\s+Holmes\s+\w+` | 34,328 | 1,388 |
| word class run | `\w{12,}` | 0 | 399 |
| Unicode word boundary | `\bcaf\w\b` | 39,186 | 29 |
| date, captures | `(\d{4})-(\d{2})-(\d{2})` | 39,113 | 1,010 |
| email-ish, captures | `([a-z]+)@([a-z]+)\.com` | 39,557 | 929 |
| is_match, end of text | `THE END\z` | 1 | (constant time) |

The last row does not depend on the haystack size. The reverse anchored
strategy scans backwards from the end and stops after a few bytes.

For comparison with Rust `regex`, PCRE2, RE2 and Hyperscan on the same
machine, use rebar: `bench/rebar/engines.toml` explains the setup.

## Compile once, keep the cache

- **Compiling is the expensive part.** It parses the pattern, builds the
  NFA, extracts literals and sets up the engines. Compile each pattern once
  and keep the `Regex`. It is read-only, so threads can share it.
- **Keep one `Cache` per thread and reuse it.** The lazy DFA keeps the
  states it has built in the cache. A warm cache makes searches allocation
  free and much faster. A new cache for every search throws that away.
- The same holds for a stream's `Scratch`.

## Ask only for what you need

From cheapest to dearest:

1. `isMatch`: stops at the first match end it sees. It does not find where
   the match starts.
2. `find` / `findIter`: one forward scan for the end, then a short reverse
   scan for the start.
3. `captures` / `capturesIter`: finds the match first, then runs a slower
   engine inside its bounds for the groups. Use `(?:…)` for groups you do
   not need, so the faster path applies more often.

For overlapping searches, `overlappingEnds` and `scan(.none)` cost one
linear pass. Asking for starts (`it.start`, `scan(.leftmost)`) adds a
reverse scan per match. With `MatchKind.all` on long inputs, zregx
switches to an NFA simulation that tracks starts in one pass, so the total
stays linear. `overlappingIter` reports every start for every end, so it
is quadratic in the worst case.

## Literals make searches fast

When every match must contain a literal, zregx searches for the literal
first with SIMD code. Only the places where it appears are handed to the
regex engines.

- **Prefix literals** (`Sherlock`, `Lon[a-z]+`, `foo|bar`) use `memchr`,
  `memmem`, Teddy or Aho-Corasick, depending on how many literals there
  are.
- **Suffix and inner literals** (`\w+ing`, `\w+@\w+`) use the reverse
  strategies: find the literal, then scan backwards to the start.
- **Frequent literals stop paying.** If the candidates are only a few bytes
  apart, the prefilter costs more than it saves. zregx measures this during
  each search and switches the prefilter off when the average skip drops
  below 8 bytes after 50 calls. It is switched back on for the next search.

`[a-z]+ing` is slower than the other literal benchmarks. The class can
contain the literal, so a reverse scan from `ing` cannot prove where the
match starts, and zregx uses the forward core path, as Rust does.

## Unicode costs, and when to opt out

Unicode mode is the default and is correct for text. Some parts of it cost
speed:

- **Unicode `\b` on non-ASCII text** is the slowest case: 29 MB/s above.
  The DFAs cannot decide a Unicode word boundary next to a non-ASCII byte,
  so they hand the search to the PikeVM. If ASCII words are enough, write
  `(?-u:\b)`. It runs on the DFA at full speed.
- **Large Unicode classes** (`\w`, `\pL`, `.`) compile to many UTF-8 byte
  ranges. They make the NFA bigger and the lazy DFA's states larger.
  `(?-u:\w)` or `[0-9A-Za-z_]` is much smaller.
- **Counted repetition of a big class**, such as `\w{100}`, copies the
  class each time. Watch `size_limit`.

## Full DFAs

A full DFA searches at one table lookup per byte with no cache. But it
can be large, and building it takes time. Keep its patterns small and
ASCII where you can. `minimize = true` shrinks it, and the sparse form
shrinks it further for a little search speed. The size limits in
`dfa.Config` turn a build that would blow up into an error.

## Streams

- A stream keeps only its current DFA state between chunks, so many open
  streams cost little memory. `db.streamMemoryBound()` gives the upper
  bound per stream.
- Chunk size does not change the answer. Very small chunks add call
  overhead.
- If the lazy DFA has to give up (Unicode `\b` on non-ASCII bytes, or a
  thrashing cache), the stream moves to the NFA simulation for the rest of
  its life. A larger `dfa_cache_capacity` makes thrashing less likely.
- `som_leftmost` runs the NFA simulation from the start. Turn it on only
  if you need match starts.

## Measuring

- `zig build bench` runs the table above. `zig build bench -- <substring>`
  runs only the benchmarks whose name contains the substring.
- `zig build rebar-runner` builds the rebar runner for comparisons with
  other engines.
- Cache counters such as `Cache.meta.last_engine` and the lazy DFA's clear
  count show which engine answered. They are meant for tests and
  diagnostics, and may change.
