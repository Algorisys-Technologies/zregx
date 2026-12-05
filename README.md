# zregx

A regular-expression library for Zig. Matching is always linear-time, so it
is safe to run untrusted patterns on untrusted input.

zregx follows the design of Rust's [`regex`](https://github.com/rust-lang/regex)
and `regex-automata` crates. It also borrows the multi-pattern and streaming
ideas of [Hyperscan](https://github.com/intel/hyperscan) /
[Vectorscan](https://github.com/VectorCamp/vectorscan). It is pure Zig, with
no libc and no C dependencies.

> **Status: early development (0.0.1).** The core features on the roadmap
> are done and tested: the syntax layer and Unicode tables, five matching
> engines (PikeVM, bounded backtracker, one-pass DFA, lazy DFA, full DFA),
> the meta engine that routes between them, SIMD literal prefilters,
> multi-pattern and overlapping scans, streaming, comptime regexes and a C
> API. They pass the Rust `regex` test suite. No release is tagged yet, and
> the API may change before 1.0. See [todo.md](todo.md) for the roadmap.

## Documentation

- [docs/syntax.md](docs/syntax.md): the full pattern syntax reference.
- [docs/engines.md](docs/engines.md): which API to use (`Regex`, `RegexSet`,
  scans, full DFAs, streams, C), match semantics, and how engines are
  chosen.
- [docs/performance.md](docs/performance.md): what makes searches fast or
  slow, with current benchmark numbers.
- API reference: run `zig build docs`, then serve `zig-out/docs` with any
  web server (for example `python3 -m http.server -d zig-out/docs`).
  Browsers do not load it from a `file://` URL.

## Contents

- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick start](#quick-start)
- [API guide](#api-guide)
- [Pattern syntax](#pattern-syntax)
- [Options](#options)
- [Errors](#errors)
- [Architecture](#architecture)
- [Testing](#testing)
- [Project layout](#project-layout)
- [License and credits](#license-and-credits)

## Features

- **Worst-case O(m · n) search.** m is the pattern size and n is the input
  length. There is no backtracking without a bound.
- **Rust `regex` syntax.** This includes named groups, inline flags, nested
  classes with set operations (`&&`, `--`, `~~`) and the Perl and ASCII
  classes.
- **Full Unicode, version 18.0.0.** It supports general categories, scripts,
  script extensions, binary properties, ages, segmentation properties and
  simple case folding. The tables are generated from the Unicode Character
  Database and checked against Rust's tables: there are zero differences.
- **Byte mode.** Turn off Unicode and UTF-8 checks to match arbitrary bytes.
- **Multiple patterns in one regex.** Every match reports which pattern
  matched. `RegexSet` says which patterns match in one scan, and `scan`
  reports every match end of every pattern to a callback, Hyperscan style.
- **Full DFAs and comptime regexes.** Build a DFA ahead of time, save it as
  bytes, load it without copying, or embed it at compile time as a matcher
  that needs no allocator and no cache.
- **Streaming.** Feed input in chunks, with the same answer as one big
  scan. Also vectored scans and a `std.Io.Reader` adapter.
- **C API.** `zregx.h` with static and shared libraries, no libc needed.
- **Explicit memory.** Every allocating function takes an
  `std.mem.Allocator`. A compiled `Regex` is immutable and can be shared
  between threads. Per-search scratch memory lives in a `Cache` that you own,
  so warm searches do not allocate.
- **Configurable resource limits.** You can limit the nesting depth and the
  program size. If a pattern goes over a limit, compilation returns an error.
  It does not crash.

Not supported: backreferences and arbitrary look-around (`(?=…)`, `(?<=…)`).
They break the linear-time guarantee. The only assertions are anchors and
word boundaries.

## Requirements

You need a Zig master toolchain, at least `0.18.0-dev.1180`. The exact version is
`minimum_zig_version` in [build.zig.zon](build.zig.zon). The std API still
changes between dev releases, so use that version or one close to it.

## Installation

Add zregx to your project:

```sh
zig fetch --save git+https://github.com/Algorisys-Technologies/zregx
```

Then import the module in your `build.zig`:

```zig
const zregx = b.dependency("zregx", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zregx", zregx.module("zregx"));
```

## Quick start

```zig
const std = @import("std");
const zregx = @import("zregx");

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    // Compile once. The Regex is read-only and safe to share.
    var re = try zregx.Regex.compile(gpa, "(?P<year>\\d{4})-(?P<month>\\d{2})", .{});
    defer re.deinit();

    // Each thread searches with its own cache.
    var cache = try re.createCache(gpa);
    defer cache.deinit();

    const text = "released 2024-05, patched 2024-11";

    if (re.find(&cache, text)) |m| {
        std.debug.print("first match: {s}\n", .{text[m.start()..m.end()]});
    }

    var caps = try re.createCaptures(gpa);
    defer caps.deinit();
    var it = re.capturesIter(&cache, text, &caps);
    while (it.next()) {
        const y = caps.name("year").?;
        std.debug.print("year {s}\n", .{text[y.start..y.end]});
    }

    const swapped = try re.replaceAll(gpa, &cache, text, "$month/$year");
    defer gpa.free(swapped);
    std.debug.print("{s}\n", .{swapped}); // released 05/2024, patched 11/2024
}
```

## API guide

The public API is in `src/root.zig`. The main types are `Regex`, `Cache`,
`Captures`, `Input`, `Match` and `Span`.

### Compiling

| Function | What it does |
|---|---|
| `Regex.compile(gpa, pattern, options)` | Compiles one pattern. |
| `Regex.compileMany(gpa, patterns, options)` | Compiles several patterns into one regex. Each match carries the index of its pattern. |
| `regex.deinit()` | Frees the regex. |
| `regex.createCache(gpa)` | Makes the scratch memory for searches. Use one cache per thread. |
| `regex.createCaptures(gpa)` | Makes a `Captures` sized for this regex. |
| `regex.patternLen()`, `groupLen(pid)`, `groupNames(pid)` | Report the patterns and their groups. |

### Searching

| Function | Returns |
|---|---|
| `isMatch(cache, haystack)` | `bool`. This is the fastest check because it stops at the first match. |
| `find(cache, haystack)` | `?Match`: the leftmost-first match. |
| `captures(cache, haystack, &caps)` | `bool`. It fills `caps` with every group of the leftmost match. |
| `findIter(cache, haystack)` | An iterator over matches that do not overlap. |
| `capturesIter(cache, haystack, &caps)` | The same, with groups. Each `next()` overwrites `caps`. |
| `whichMatches(cache, input, &set)` | Fills a `PatternSet` with the patterns that match. Use `match_kind = .all` to get every pattern. |

A `Match` has `pattern`, `span`, `start()`, `end()` and `isEmpty()`.
`Captures.get(i)` and `Captures.name("x")` return `?Span`. The result is
`null` if the group did not take part in the match.

Iterators follow Rust's rules for empty matches. They always make progress.
They never report an empty match where the previous match ended. In UTF-8
mode, they never split a codepoint.

### Searching part of a haystack

The `*Input` variants (`isMatchInput`, `search`, `searchCaptures`,
`findIterInput`, `capturesIterInput`) take an `Input`:

```zig
var in = zregx.Input.init(haystack);
in.span = .{ .start = 10, .end = 40 }; // search only this range
in.anchored = .yes;                    // the match must start at span.start
// in.anchored = .{ .pattern = 2 };    // ...and it must come from pattern 2
// in.earliest = true;                 // stop at the first match end seen
const m = re.search(&cache, in);
```

The span limits where a match can be. Assertions still see the whole
haystack. For example, `\b` at `span.start` looks at the byte before it.

### Many patterns at once: `RegexSet`

`RegexSet` compiles many patterns into one automaton and reports which of
them match, in a single scan:

```zig
var set = try zregx.RegexSet.compile(gpa, &.{ "\\w+", "\\d+", "foo", "bar" }, .{});
defer set.deinit();
var cache = try set.createCache(gpa);
defer cache.deinit();
var found = try set.createPatternSet(gpa);
defer found.deinit(gpa);

set.matches(&cache, "foobar", &found);
// found.contains(0) and found.contains(2) and found.contains(3); not 1
```

`matchesInput` takes an `Input` for sub-spans and anchored scans. To learn
where each pattern matches, use `scan` or `overlappingEnds` (every match
end), or `findEachPattern` on a `Regex.compileMany` (each pattern's own
leftmost match). [docs/engines.md](docs/engines.md) has examples.

### Full DFAs, streams and C

These have their own sections in [docs/engines.md](docs/engines.md):

- `zregx.engine.dfa`: full DFAs (`buildDense`, `toBytes`, `denseFromBytes`)
  and comptime regexes (`comptimeRegex`, with the `addDfaRegex` build step).
- `zregx.StreamDatabase`: streaming, vectored and `std.Io.Reader` scans.
- `include/zregx.h`: the C API (`zig build lib`).

### Replacing, splitting and escaping

- `replace`, `replaceAll` and `replaceN(…, limit)` return a new slice that
  the caller owns. In the replacement text:
  - `$1` or `${1}` inserts a group by number.
  - `$name` or `${name}` inserts a named group.
  - `$$` inserts a literal `$`.

  A bare reference is as long as possible, so `$1a` means the group named
  `1a`. Write `${1}a` to get group 1 followed by `a`.
- `split(cache, haystack)` and `splitN(cache, haystack, limit)` iterate over
  the text between matches.
- `zregx.escape(gpa, text)` escapes every meta character, so a pattern built
  from `text` matches it literally.

## Pattern syntax

The syntax is the same as Rust `regex`. Summary (the full reference, with
tested examples, is [docs/syntax.md](docs/syntax.md)):

| Syntax | Meaning |
|---|---|
| `.` | Any character except `\n` (with the `s` flag, any character) |
| `[a-z]`, `[^0-9]`, `[[:alpha:]]` | Character classes, negation, ASCII classes |
| `[a-z&&[^aeiou]]`, `[\w--\d]`, `[a-g~~c-k]` | Intersection, difference, symmetric difference |
| `\d \w \s` and `\D \W \S` | Digit, word and space characters (Unicode-aware by default) |
| `\pL`, `\p{Greek}`, `\p{sc=Greek}`, `\P{…}` | Unicode properties and their negation |
| `x* x+ x? x{n} x{n,} x{n,m}` | Repetition. Add `?` for the lazy form. |
| `(x)`, `(?P<name>x)`, `(?<name>x)`, `(?:x)` | Capturing, named and non-capturing groups |
| `x\|y` | Alternation (leftmost-first: the first alternative that matches wins) |
| `^ $ \A \z` | Line and text anchors |
| `\b \B \b{start} \b{end} \< \> \b{start-half} \b{end-half}` | Word boundaries |
| `\x7F \x{10FFFF} \u{…} \U{…} \n \t …` | Escapes |
| `(?flags)`, `(?flags:x)` | Inline flags; `-` turns a flag off, as in `(?i-s:…)` |

Inline flags:

| Flag | Meaning |
|---|---|
| `i` | Case-insensitive matching (Unicode simple case folding) |
| `m` | Multi-line: `^` and `$` also match at line boundaries |
| `s` | `.` also matches `\n` |
| `U` | Swap greedy and lazy repetition |
| `u` | Unicode mode (on by default) |
| `R` | CRLF mode: `\r\n` counts as a line terminator |
| `x` | Ignore whitespace and allow `#` comments |

## Options

Pass a `zregx.Options` to `compile` or `compileMany`. Every field has a
default.

| Field | Default | Meaning |
|---|---|---|
| `case_insensitive`, `multi_line`, `dot_matches_new_line`, `swap_greed`, `ignore_whitespace`, `crlf` | `false` | The same as the `i m s U x R` flags, but for the whole pattern |
| `unicode` | `true` | Unicode-aware classes, `.`, `\b` and case folding |
| `utf8` | `true` | Matches must be valid UTF-8. Turn it off to match arbitrary bytes. |
| `line_terminator` | `'\n'` | The byte that `(?m:^)`, `(?m:$)` and `.` treat as end of line |
| `match_kind` | `.leftmost_first` | `.all` reports every pattern that matches (for multi-pattern scans) |
| `nest_limit` | `250` | Maximum nesting depth of the pattern |
| `size_limit` | 10 MiB | Approximate limit on the compiled program size |
| `diagnostic` | `null` | Points to a `Diagnostic` that is filled in when compilation fails |

## Errors

`compile` returns one of these errors:

- `error.InvalidPattern`: a syntax error.
- `error.PatternTooBig`: the program is over `size_limit`.
- `error.OutOfMemory`.

To find out where an error is, pass a `Diagnostic`:

```zig
var diag: zregx.Diagnostic = .{};
_ = zregx.Regex.compile(gpa, "a(b", .{ .diagnostic = &diag }) catch {
    // diag.kind == .group_unclosed, diag.span = where in the pattern,
    // diag.pattern_index = which pattern (for compileMany)
    std.debug.print("{s}\n", .{diag.message()});
};
```

`Diagnostic.format(pattern, writer)` prints the pattern and underlines the
error with carets.

## Architecture

```
pattern ─► Parser ─► AST ─► Translator ─► HIR ─► NFA compiler ─► Thompson NFA (bytes)
                                                                   │
              ┌─────────────┬──────────────────┬───────────────────┼───────────────┐
              ▼             ▼                  ▼                   ▼               ▼
           PikeVM    Bounded backtracker   One-pass DFA        Lazy DFA        Full DFA
       (always works)  (small inputs)    (anchored + groups)  (fast scans)  (ahead of time)
              └─────────────┴──────────────────┴───────────────────┴───────────────┘
                                         ▼
                meta engine (Regex, RegexSet): picks an engine and a prefilter
                stream: lazy DFA + NFA simulation, state kept between chunks
```

- **Syntax** (`src/syntax/`). A parser turns the pattern into an AST that
  keeps source spans. A translator resolves flags, case folding and Unicode
  classes, and produces a simplified HIR.
- **Unicode** (`src/unicode/`). Generated tables and lookups for properties,
  Perl classes and case folding.
- **Thompson NFA** (`src/nfa/`). The NFA matches bytes. Unicode classes
  compile to UTF-8 byte automata. Every state carries a pattern ID, so
  multi-pattern support is built in. The compiler can also build reverse
  NFAs.
- **PikeVM** (`src/engine/pikevm.zig`). It simulates the NFA with full
  capture support. It works for every pattern and input, and is the
  reference the other engines are tested against.
- **Lazy DFA** (`src/engine/lazy.zig`). It builds DFA states on demand into
  a bounded cache. A forward scan finds where the match ends, and a reverse
  scan finds where it starts. If the cache thrashes, it gives up so a slower
  engine can take over. The give-up rule works like Rust's.
- **Bounded backtracker** (`src/engine/backtrack.zig`). Backtracking with a
  visited set of (state, position) pairs, so it stays linear. Fast for
  capture groups on short spans.
- **One-pass DFA** (`src/engine/onepass.zig`). For regexes where at most one
  thread is alive at each step, it reports capture groups in one DFA pass.
  Anchored searches only.
- **Meta engine** (`src/meta/meta.zig`). `Regex` uses it. For match bounds it
  runs the lazy DFA. For capture groups it uses the one-pass DFA when it
  can; otherwise the lazy DFA finds the match and the backtracker or the
  PikeVM finds the groups inside it. If an engine gives up, the next one
  answers. The result is the same whichever engine answers.
- **Literals and prefilters** (`src/literal/`, `src/prefilter/`). The meta
  engine extracts the literals every match must start with and searches for
  them with SIMD `memchr`/`memmem`, Teddy or Aho-Corasick. The lazy DFA jumps
  to the next candidate whenever no match is in progress. A pattern that is
  only literals (no groups or assertions) skips the regex engines entirely.
  A prefilter that finds candidates too often is switched off for the rest
  of the search.
- **Full DFA** (`src/engine/dfa/`). Determinizes the whole NFA ahead of
  time, with optional minimization and a sparse form. Serializes to bytes
  that load without copying, and loads at comptime.
- **Streams** (`src/stream/`). Hyperscan-style stream mode: a small
  per-stream state, a per-thread scratch, and the same answers however the
  input is split.

## Performance

`zig build bench` (ReleaseFast) on its 8 MiB corpus, on a shared x86-64
machine with AVX2:

| Pattern | MB/s |
|---|---|
| `Sherlock Holmes` (rare literal) | 13,211 |
| `Sherlock\|Holmes\|Watson\|Irene\|Adler` | 1,845 |
| `Lon[a-z]+` | 1,271 |
| `\w+\s+Holmes\s+\w+` (inner literal) | 1,388 |
| `(\d{4})-(\d{2})-(\d{2})` with captures | 1,010 |
| `\bcaf\w\b` (Unicode `\b`, slowest case) | 29 |

[docs/performance.md](docs/performance.md) has the full table and explains
what makes a search fast or slow. `zig build rebar-runner` builds a
[rebar](https://github.com/BurntSushi/rebar) runner for direct comparison
with Rust, PCRE2, RE2 and Hyperscan; see `bench/rebar/engines.toml`.

## Testing

```sh
zig build test                        # unit tests + the Rust regex suite, all engines
zig build test -Dsuite-filter=/       # same, and print pass/fail/skip per engine
zig build test -Dsuite-filter=fowler  # run only suite tests whose group/name contain "fowler"
zig build test-unit                   # unit tests only
zig build test-c                      # the C API test program
zig build test-comptime               # comptime / build-time DFA regexes
zig build test --fuzz                 # fuzz: parser, meta vs PikeVM, stream vs block
zig build bench                       # throughput benchmark (ReleaseFast)
zig build docs                        # API reference into zig-out/docs
zig build gen-unicode -- <ucd-dir>    # regenerate src/unicode/tables.zig from the UCD
```

The correctness oracle is the TOML test suite from Rust's `regex` crate. It
is vendored in `testdata/rust/` and converted to `suite.json` by
`tools/toml2json.py`. Each test runs three checks (is-match, find,
captures) against every engine. An engine skips a check only when it cannot
answer it, for example captures on a DFA. Current results:

| Engine | Pass | Fail | Skip |
|---|---|---|---|
| `Regex` (public API, meta engine) | 3584 | 0 | 77 |
| Meta, reverse strategies off / lazy DFA off / starved cache / PikeVM only | 3584 each | 0 | 77 |
| Meta vs PikeVM-only, 9,000 random literal-heavy searches | all agree | 0 | — |
| PikeVM | 3507 | 0 | 154 |
| Bounded backtracker | 3399 | 0 | 262 |
| Lazy DFA | 3026 | 0 | 635 |
| Full DFA: dense, minimized, sparse, and both loaded from bytes | 3097 each | 0 | 564 |
| One-pass DFA | 500 | 0 | 3142 |
| Streams, with and without start of match | 902 each | 0 | 2759 |

The skipped checks:

- **All engines:** overlapping captures, and the leftmost-longest tests. zregx
  does not support leftmost-longest.
- **Lazy DFA, in addition:** capture groups, and searches with a Unicode
  `\b` on non-ASCII text. A DFA can't answer those, so they go to an NFA
  engine.
- **Backtracker, in addition:** overlapping and earliest-match searches,
  which it doesn't support (as in Rust).
- **One-pass DFA, in addition:** regexes that aren't one-pass, and
  unanchored searches.
- **Full DFAs, in addition:** capture groups, quits on Unicode `\b`, and
  patterns over the DFA size limits.
- **Streams, in addition:** everything except "is there a match" and
  "which patterns match": a stream reports match ends, not
  leftmost-first spans. Random tests check streams against an
  independent oracle instead, over random splits of the input.

The "starved" meta variant gives the lazy DFA the smallest cache it
accepts, so it clears and gives up constantly; that run checks that every
fallback gives the same answers.

Randomized differential tests also check that each engine agrees with the
PikeVM, that overlapping and per-pattern searches agree with brute force,
and that streamed input gives the same matches as one block. Every code
sample in the docs runs as a test (`tests/doc_examples.zig`).

## Project layout

```
src/root.zig          public API surface
src/regex.zig         Regex, Cache, Captures, iterators, replace/split/escape
src/core.zig          PatternID, Span, Match, Input, MatchKind, PatternSet
src/syntax/           parser, AST, HIR, translator, interval sets, errors
src/unicode/          generated UCD tables (do not edit) + lookups
src/nfa/              Thompson NFA compiler
src/engine/           PikeVM, bounded backtracker, one-pass DFA, lazy DFA
src/engine/dfa/       full DFAs: determinize, minimize, dense, sparse, serialize, comptime
src/meta/             meta engine: picks an engine per search; overlapping searches
src/set/              RegexSet (which patterns match)
src/stream/           streaming, vectored and std.Io.Reader scans
src/c_api.zig         C API (include/zregx.h)
src/literal/          literal extraction from HIR
src/prefilter/        SIMD memchr/memmem, Teddy, Aho-Corasick
src/util/             UTF-8 helpers, look-around matcher, sparse sets
tests/                test-suite harness and per-engine adapters
testdata/rust/        vendored Rust regex test suite (MIT)
tools/                Unicode table generator, TOML→JSON converter, DFA generator
bench/                throughput benchmark (zig build bench), rebar runner
docs/                 syntax reference, engine guide, performance notes
include/, examples/   C header and C example
```

[CLAUDE.md](CLAUDE.md) (also `AGENTS.md`) has the design rules and
conventions for contributors.

## License and credits

zregx is dual-licensed under either of

- the [MIT License](LICENSE-MIT), or
- the [Apache License, Version 2.0](LICENSE-APACHE),

at your option (SPDX: `MIT OR Apache-2.0`).

MIT is short and permissive. Apache-2.0 adds an explicit patent grant and
patent-retaliation clause. Dual licensing lets each user pick the one that
fits, and it matches the Rust `regex` crates zregx learns from.

Unless you state otherwise, any contribution you intentionally submit for
inclusion in zregx, as defined in the Apache-2.0 license, is dual-licensed as
above, with no additional terms or conditions.

zregx ports the design, and in places the code, of the Rust `regex`,
`regex-syntax` and `regex-automata` crates by Andrew Gallant and the Rust
project (MIT/Apache-2.0). Ported files say so in their header comment. The
Unicode tables come from the Unicode Character Database (Unicode License v3).
See [THIRD_PARTY.md](THIRD_PARTY.md) for the full notices.
