# zregx roadmap

Core features only, in build order. No bugs here (see CLAUDE.md).

## 0. Foundation
- [ ] `build.zig` / `build.zig.zon` with module, tests, `minimum_zig_version`
- [ ] Core types: `PatternID`, `StateID`, `Span`, `Match`, `MatchKind`, `Config`, error set + diagnostic
- [ ] Test harness that loads the Rust `regex` TOML test suite and runs it against any engine

## 1. Syntax
- [ ] Parser: pattern → AST with source spans and helpful error messages
- [ ] Literals, escapes, `.`, alternation, concatenation, groups (capturing, non-capturing, named)
- [ ] Repetition: `* + ? {n} {n,} {n,m}` and lazy variants
- [ ] Inline flags: `i m s U x u` (scoped and global)
- [ ] Character classes: ranges, negation, nested sets, `&&` `--` `~~` set operations
- [ ] Perl classes `\d \w \s`, ASCII classes `[[:alpha:]]`
- [ ] Assertions: `^ $ \A \z \b \B` and half word boundaries
- [ ] Translator: AST → HIR (flag resolution, class folding, simplification)
- [ ] Nesting-depth limit

## 2. Unicode
- [ ] UCD table generator (`zig build gen-unicode`) with checked-in output
- [ ] General categories, scripts, script extensions, binary properties (`\p{…}`)
- [ ] Simple case folding for case-insensitive matching
- [ ] Unicode-aware `\w \d \s \b`
- [ ] `bytes` mode: disable Unicode, allow matching invalid UTF-8

## 3. Thompson NFA
- [ ] HIR → byte-based NFA compiler
- [ ] UTF-8 range compiler (Unicode classes → byte-range automata)
- [ ] Capture slots and group-name mapping
- [ ] Look-around states for anchors and word boundaries (incl. multiline, CRLF)
- [ ] Multi-pattern NFA with pattern IDs
- [ ] Reverse NFA (for finding match starts)
- [ ] NFA size limit

## 4. PikeVM and first public API
- [ ] PikeVM with captures, leftmost-first semantics, `Cache`
- [ ] `Regex.compile`, `isMatch`, `find`, `captures`
- [ ] Iterators: `findIter`, `capturesIter` (correct empty-match handling)
- [ ] `replace`, `replaceAll` with `$1` / `${name}` expansion, `split`, `splitN`
- [ ] Anchored searches and searching a sub-slice (`Input` with span)
- [ ] `escape()` for literal text

## 5. Faster NFA engines
- [ ] Bounded backtracker (visited-set bounded, small inputs, captures)
- [ ] One-pass DFA (anchored searches with captures in one pass)

## 6. Lazy DFA
- [ ] Byte classes (alphabet compression)
- [ ] Lazy DFA with bounded cache, cache clearing and give-up heuristic
- [ ] Forward search for match end, reverse search for match start
- [ ] Look-around support (word boundaries via look-behind state bits)
- [ ] Multi-pattern match states

## 7. Literals and prefilters
- [ ] Literal extraction from HIR: prefix, suffix and inner literal sequences
- [ ] SIMD `memchr` / `memchr2` / `memchr3` and `memrchr` (`@Vector`, scalar fallback)
- [ ] `memmem` substring search (two-way + SIMD rare-byte heuristic)
- [ ] Teddy: SIMD multi-literal search for small literal sets
- [ ] Aho-Corasick (NFA + DFA forms, leftmost-first and overlapping)
- [ ] Prefilter interface with effectiveness tracking (turn off when useless)

## 8. Meta engine
- [ ] Strategy selection: pure literal, prefilter + engine, reverse suffix, reverse inner, anchored
- [ ] Engine chain: one-pass → backtracker → lazy DFA → PikeVM fallbacks
- [ ] Unified `Regex` built on meta with the same API as phase 4

## 9. Multi-pattern
- [ ] `RegexSet`: which patterns match, in one scan
- [ ] Per-pattern matches and captures (`MatchKind.all`, overlapping matches)
- [ ] Callback match reporting with early stop (Hyperscan style)

## 10. Full DFA, serialization and comptime
- [ ] Dense DFA via determinization and minimization
- [ ] Sparse DFA representation
- [ ] Serialize / deserialize DFAs (zero-copy load from bytes)
- [ ] Comptime regex: compile a pattern at comptime to a specialized matcher

## 11. Streaming and vectored scanning
- [ ] Stream mode: feed input in chunks, keep state between chunks, report match ends
- [ ] Optional start-of-match tracking in stream mode
- [ ] Vectored mode: scan a list of buffers as one logical input
- [ ] `std.Io.Reader` adapter for searching a stream

## 12. Release
- [ ] API docs and guide (syntax reference, engine choice, performance notes)
- [ ] Benchmark suite (`zig build bench`) and rebar engine definition
- [ ] Continuous fuzzing targets: parser, cross-engine agreement, streaming vs. block
- [ ] C ABI (`zregx.h`) for use from other languages
- [ ] Tagged release usable via `zig fetch`
