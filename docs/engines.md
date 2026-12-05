# Choosing an API and an engine

zregx has several entry points. They all use the same syntax and all run
in linear time. They differ in what they report and what they cost. The
code samples here are checked by `tests/doc_examples.zig`.

## Which API to use

| You want | Use |
|---|---|
| Does it match? Where? Which groups? | `Regex`: `isMatch`, `find`, `captures`, `findIter` |
| Which of many patterns match | `RegexSet.matches` |
| Every match end of every pattern, with an early stop | `Regex.scan` / `RegexSet.scan`, or `overlappingEnds` |
| Each pattern's own leftmost match, from one regex | `findEachPattern`, `findPattern`, `capturesPattern` |
| No allocation and no cache at search time; tables built ahead of time | Full DFA: `engine.dfa.buildDense`, `denseFromBytes`, `comptimeRegex` |
| Input that arrives in pieces (network, files, logs) | `StreamDatabase` and `Stream` |
| Use from C or another language | `zig build lib`, `include/zregx.h` |

`Regex` is the right default. It picks a fast engine per search and falls
back by itself, so you rarely need to choose an engine by hand.

## Match semantics

`Options.match_kind` decides what a search reports.

- **`.leftmost_first`** (default). The match that starts first wins. Among
  matches that start there, the pattern prefers earlier alternatives and
  greedy repeats, as Perl does. `find` and `findIter` report one match per
  position, without overlaps.
- **`.all`**. Every pattern, every match end. `RegexSet` and streams always
  use it. `whichMatches` needs it to report every pattern; with
  leftmost-first it can stop after the first.

When several patterns end at the same offset, overlapping searches report
them in NFA priority order: matches that started earlier come first. With
patterns `foo`, `oo`, `f(o+)` on `foo`, the ends at offset 3 come out as
pattern 0, pattern 2, then pattern 1 (which started at 1).

## Overlapping matches and callback scans

```zig
var re = try zregx.Regex.compileMany(gpa, &.{ "foo", "oo", "f(o+)" }, .{ .match_kind = .all });
defer re.deinit();
var cache = try re.createCache(gpa);
defer cache.deinit();

var it = re.overlappingEnds(&cache, zregx.Input.init("foo"));
while (it.next()) |hm| {
    const start = it.start(hm); // optional: costs a reverse scan
    std.debug.print("pattern {d}: [{d}, {d})\n", .{ hm.pattern, start, hm.offset });
}
// pattern 2: [0, 2)   pattern 0: [0, 3)   pattern 2: [0, 3)   pattern 1: [1, 3)
```

`scan` is the same search with a callback, as in Hyperscan's block mode. The
callback returns `.stop` to end the scan early:

```zig
var set = try zregx.RegexSet.compile(gpa, &.{ "error", "warn(ing)?", "\\d{3}" }, .{});
defer set.deinit();
var cache = try set.createCache(gpa);
defer cache.deinit();

const Counter = struct {
    hits: [3]usize = .{ 0, 0, 0 },
    fn onMatch(self: *@This(), m: zregx.ScanMatch) zregx.ScanAction {
        self.hits[m.pattern] += 1;
        // Stop the whole scan at the first error.
        return if (m.pattern == 0) .stop else .@"continue";
    }
};
var c: Counter = .{};
const stopped = set.scan(&cache, zregx.Input.init("warn 404, warning 500, error 503"), .none, &c, Counter.onMatch);
// stopped == true; c.hits == .{ 1, 3, 2 }
```

Pass `.leftmost` instead of `.none` to get each match's leftmost start in
`m.start`.

`overlappingIter` reports every overlapping span, every start for every end.
That is what Rust's test suite checks, but it is quadratic in the worst case
(`.*` matches every substring). Prefer `overlappingEnds`.

## Per-pattern matches

A multi-pattern `find` reports one match: the leftmost one, from whichever
pattern wins there. `findEachPattern` reports, for every pattern, the match
it would find if it had been compiled alone. It does one reverse scan for
all patterns, not one search each.

```zig
var re = try zregx.Regex.compileMany(gpa, &.{ "\\w+", "\\d+", "x(\\d)" }, .{});
defer re.deinit();
var cache = try re.createCache(gpa);
defer cache.deinit();

const in = zregx.Input.init("ab x12 cd");
var out: [3]?zregx.Match = undefined;
re.findEachPattern(&cache, in, &out);
// out[0] = [0, 2) "ab"   out[1] = [4, 6) "12"   out[2] = [3, 5) "x1"
// A plain `re.find` reports only [0, 2): pattern 0 wins there.

var caps = try re.createCaptures(gpa);
defer caps.deinit();
_ = re.capturesPattern(&cache, in, 2, &caps); // caps.get(1) = [4, 5) "1"
```

## Full DFAs

A full DFA is built once, ahead of time. Searching is one table lookup per
byte, needs no cache and never allocates. The DFA can be saved as bytes and
loaded back without copying.

```zig
var re = try dfa.buildDense(gpa, &.{"[a-z]+ing"}, .{ .dfa = .{ .minimize = true } });
defer re.deinit();
const m = (try re.find("singing in the rain")).?; // [0, 7)

// Save the tables; load them later without copying or allocating.
const bytes = try re.toBytes(gpa);
defer gpa.free(bytes);
const loaded = try dfa.denseFromBytes(bytes); // borrows `bytes`
const m2 = (try loaded.find("singing in the rain")).?; // same match
```

(`dfa` is `zregx.engine.dfa`.)

Use a full DFA when:

- the pattern is small or fixed, and
- you search often, or you cannot keep a per-thread cache, or you want the
  tables in read-only memory.

Avoid it for large Unicode patterns. Building one can take exponential time
and memory; `dfa.Config.dfa_size_limit` and `determinize_size_limit` stop
it with an error first. `minimize = true` often makes the DFA much smaller
but builds more slowly. `toSparse` gives a smaller, slightly slower form.

A full DFA reports match spans only, not capture groups. Searches return
`error.Quit` when a pattern with a Unicode `\b` meets a non-ASCII byte; use
`Regex` for that input, or `(?-u:\b)` in the pattern.

Bytes from `toBytes` are in the machine's byte order and must be loaded
from an 8-byte aligned buffer. `denseFromBytes` checks every field and
table bound first, so bad input returns an error, never a crash.

### Comptime regexes

`comptimeRegex(@embedFile(...))` turns a serialized dense regex into a type
with constant tables. Searches need no allocator, no cache and no state.

The Zig compiler cannot run the regex compiler itself at comptime: the
parser and the determinizer allocate, and allocators do not work at
comptime. So a build step compiles the pattern, and the program embeds the
result. In your `build.zig`:

```zig
const zregx_dep = b.dependency("zregx", .{});
const word = @import("zregx").addDfaRegex(b, zregx_dep, "word.dfa", &.{"\\w+"}, .{});
exe_mod.addAnonymousImport("word.dfa", .{ .root_source_file = word });
```

In your program:

```zig
const re = zregx.engine.dfa.comptimeRegex(@embedFile("word.dfa"));
const m = try re.find("hello world");
```

`DfaRegexOptions` has `case_insensitive`, `unicode`, `utf8`, `minimize`
(on by default), `sparse` and `match_all`. The tests for this are in
`tests/comptime_regex.zig` (`zig build test-comptime`).

## Streaming

A `StreamDatabase` matches input that arrives in pieces. The answer does
not depend on where the pieces split, even inside a UTF-8 sequence or next
to a `\b`. It reports every match end of every pattern (`MatchKind.all`),
in end order, to a callback.

```zig
const db = try zregx.StreamDatabase.compileMany(gpa, &.{ "hello", "wor\\w+" }, .{ .som_leftmost = true });
defer db.destroy();
var scratch = try db.createScratch(gpa); // one per thread
defer scratch.deinit();

const Print = struct {
    fn onMatch(_: void, m: stream.Match) stream.Action {
        std.debug.print("pattern {d}: [{?d}, {d})\n", .{ m.pattern, m.start, m.end });
        return .@"continue";
    }
};
var s = db.openStream(gpa); // one per logical input; small
defer s.deinit();
_ = try s.scan(&scratch, "hel", {}, Print.onMatch);
_ = try s.scan(&scratch, "lo wo", {}, Print.onMatch); // pattern 0: [0, 5)
_ = try s.scan(&scratch, "rld", {}, Print.onMatch); // pattern 1: [6, 10), [6, 11)
_ = try s.finish(&scratch, {}, Print.onMatch);
```

(`stream` is `zregx.stream`.)

- **Database**: immutable, shared by all threads.
- **Scratch**: working memory, one per thread. It holds the lazy DFA cache,
  so keep it warm.
- **Stream**: the state of one input between `scan` calls. It is small
  (`db.streamMemoryBound()` bytes at most). `clone` copies it; `reset`
  reuses it.

`\z` and `$` match only at `finish`. `\A` and `^` match only at the start
of the stream. `db.scanVector(&scratch, buffers, …)` scans a list of
buffers as one input, and `s.scanReader(&scratch, &reader, …)` scans a
`std.Io.Reader` until it ends.

`som_leftmost = true` adds the leftmost start to each match. It costs
speed: the scan runs as an NFA simulation instead of a DFA.

`Regex.scan` gives the same reports when the whole input is in memory. Use
a stream when it is not.

## How `Regex` picks an engine

`Regex` wraps the meta engine (`src/meta/meta.zig`). At compile time it
picks a strategy:

| Strategy | When | What it does |
|---|---|---|
| Pure literal | The pattern is only literals, with no groups or assertions | A literal search is the whole answer |
| Reverse anchored | The pattern ends with `$` or `\z` | Scans backwards from the end of the text |
| Reverse suffix | The pattern ends in a literal, such as `\w+ing` | Finds the literal, then scans backwards for the start |
| Reverse inner | A literal sits in the middle, such as `\w+@\w+` | Finds the literal, scans backwards, then forwards |
| Core | Everything else | Prefix-literal prefilter, then the engines below |

The reverse strategies give up and hand over to the core when they would
re-scan too much, or when their literal turns out to be too common.

For each search, the core runs the cheapest engine that can answer:

| Engine | Answers | Gives up when |
|---|---|---|
| Lazy DFA | Match bounds | Its cache thrashes, or a Unicode `\b` meets a non-ASCII byte |
| One-pass DFA | Capture groups, anchored, one-pass patterns only | Pattern is not one-pass, or too big |
| Bounded backtracker | Capture groups on short spans | The span is too long for its visited set |
| PikeVM | Everything | Never |

To find groups, the lazy DFA first finds the match bounds. Then the
one-pass DFA, the backtracker or the PikeVM finds the groups inside those
bounds. Every engine gives the same answer. The test suite checks this by
running each strategy with the faster engines turned off.

To force or tune engines, build a `meta.Meta` directly with a `meta.Config`
(cache sizes, `use_lazy`, `use_prefilter`, `use_reverse_*`). This is mainly
for tests and experiments.

## Threads

A compiled `Regex`, `RegexSet`, full DFA or `StreamDatabase` is read-only.
Share it between threads. Mutable state lives in a `Cache`, a `Scratch` or
a `Stream`, which you own. Use one per thread. Searches with a warm cache
do not allocate.

## From C

`zig build lib` installs `libzregx.a`, `libzregx.so` and `zregx.h`. The C
API covers compiling, `is_match`, `find`, captures, `replace_all` and
regex sets, with a custom allocator if you want one. The header documents
the rules for strings, errors and threads. `examples/c/example.c` is a
complete program (`zig build example-c`), and `tests/c/test.c` exercises
every function (`zig build test-c`).

Overlapping scans, streams and full DFAs are not in the C API yet.
