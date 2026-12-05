# zregx roadmap

Core features only, in build order. No bugs here (see CLAUDE.md).

## 0. Foundation
- [x] `build.zig` / `build.zig.zon` with module, tests, `minimum_zig_version`
- [x] Core types: `PatternID`, `StateID`, `Span`, `Match`, `MatchKind`, `Config`, error set + diagnostic
- [x] Test harness that loads the Rust `regex` TOML test suite and runs it against any engine

## 1. Syntax
- [x] Parser: pattern → AST with source spans and helpful error messages
- [x] Literals, escapes, `.`, alternation, concatenation, groups (capturing, non-capturing, named)
- [x] Repetition: `* + ? {n} {n,} {n,m}` and lazy variants
- [x] Inline flags: `i m s U x u` (scoped and global)
- [x] Character classes: ranges, negation, nested sets, `&&` `--` `~~` set operations
- [x] Perl classes `\d \w \s`, ASCII classes `[[:alpha:]]`
- [x] Assertions: `^ $ \A \z \b \B` and half word boundaries
- [x] Translator: AST → HIR (flag resolution, class folding, simplification)
- [x] Nesting-depth limit

## 2. Unicode
- [x] UCD table generator (`zig build gen-unicode`) with checked-in output
- [x] General categories, scripts, script extensions, binary properties (`\p{…}`)
- [x] Simple case folding for case-insensitive matching
- [x] Unicode-aware `\w \d \s \b`
- [x] `bytes` mode: disable Unicode, allow matching invalid UTF-8

## 3. Thompson NFA
- [x] HIR → byte-based NFA compiler
- [x] UTF-8 range compiler (Unicode classes → byte-range automata)
- [x] Capture slots and group-name mapping
- [x] Look-around states for anchors and word boundaries (incl. multiline, CRLF)
- [x] Multi-pattern NFA with pattern IDs
- [x] Reverse NFA (for finding match starts)
- [x] NFA size limit

## 4. PikeVM and first public API
- [x] PikeVM with captures, leftmost-first semantics, `Cache`
- [x] `Regex.compile`, `isMatch`, `find`, `captures`
- [x] Iterators: `findIter`, `capturesIter` (correct empty-match handling)
- [x] `replace`, `replaceAll` with `$1` / `${name}` expansion, `split`, `splitN`
- [x] Anchored searches and searching a sub-slice (`Input` with span)
- [x] `escape()` for literal text

## 5. Faster NFA engines
- [x] Bounded backtracker (visited-set bounded, small inputs, captures)
- [x] One-pass DFA (anchored searches with captures in one pass)

## 6. Lazy DFA
- [x] Byte classes (alphabet compression)
- [x] Lazy DFA with bounded cache, cache clearing and give-up heuristic
- [x] Forward search for match end, reverse search for match start
- [x] Look-around support (word boundaries via look-behind state bits)
- [x] Multi-pattern match states

## 7. Literals and prefilters
- [x] Literal extraction from HIR: prefix, suffix and inner literal sequences
- [x] SIMD `memchr` / `memchr2` / `memchr3` and `memrchr` (`@Vector`, scalar fallback)
- [x] `memmem` substring search (two-way + SIMD rare-byte heuristic)
- [x] Teddy: SIMD multi-literal search for small literal sets
- [x] Aho-Corasick (NFA + DFA forms, leftmost-first and overlapping)
- [x] Prefilter interface with effectiveness tracking (turn off when useless)

## 8. Meta engine
- [x] Strategy selection: pure literal, prefilter + engine, reverse suffix, reverse inner, anchored
- [x] Engine chain: one-pass → backtracker → lazy DFA → PikeVM fallbacks
- [x] Unified `Regex` built on meta with the same API as phase 4

## 9. Multi-pattern
- [x] `RegexSet`: which patterns match, in one scan
- [x] Per-pattern matches and captures (`MatchKind.all`, overlapping matches)
- [x] Callback match reporting with early stop (Hyperscan style)

## 10. Full DFA, serialization and comptime
- [x] Dense DFA via determinization and minimization
- [x] Sparse DFA representation
- [x] Serialize / deserialize DFAs (zero-copy load from bytes)
- [x] Comptime regex: compile a pattern at comptime to a specialized matcher

## 11. Streaming and vectored scanning
- [x] Stream mode: feed input in chunks, keep state between chunks, report match ends
- [x] Optional start-of-match tracking in stream mode
- [x] Vectored mode: scan a list of buffers as one logical input
- [x] `std.Io.Reader` adapter for searching a stream

## 12. Release
- [ ] API docs and guide (syntax reference, engine choice, performance notes)
- [ ] Benchmark suite (`zig build bench`) and rebar engine definition
- [ ] Continuous fuzzing targets: parser, cross-engine agreement, streaming vs. block
- [ ] C ABI (`zregx.h`) for use from other languages
- [ ] Tagged release usable via `zig fetch`
