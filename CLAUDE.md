# zregx — agent guide

A fast, safe, reusable regular-expression library for Zig. It follows the
design of Rust's `regex` / `regex-automata` crates and borrows the multi-pattern
and streaming ideas of Hyperscan / Vectorscan.

`AGENTS.md` is a symlink to this file. Edit `CLAUDE.md` only.
The feature roadmap is [todo.md](todo.md).

## Goals

- **Linear-time matching, always.** Search time is O(m · n) in the worst case
  (m = regex size, n = input length). The library never backtracks without a
  bound. This makes it safe for untrusted patterns and untrusted input.
- **Fast in the common case.** Literal prefilters (SIMD `memchr`, Teddy,
  Aho-Corasick) and a lazy DFA do most of the work. The NFA simulation is the
  fallback, not the default.
- **Idiomatic Zig.** Explicit allocators. No hidden global state. No allocation
  in the search hot path once the cache is warm. Errors are error unions with a
  diagnostic that has the source span.
- **Licensed `MIT OR Apache-2.0`.** New files carry no per-file license header; the repo-level license files apply.
- **Usable as a package.** `zig fetch` + `b.dependency("zregx", ...)`. No
  libc and no C dependencies.

## Non-goals

- Backreferences and arbitrary look-around (`(?=…)`, `(?<=…)`). They break the
  linear-time guarantee. The only supported assertions are anchors (`^ $ \A \z`)
  and word boundaries (`\b \B` and their half variants).
- Bug-for-bug compatibility with PCRE. Syntax follows Rust `regex`.

## Architecture

The pipeline has layers. Each layer has one job and its own tests.

```
pattern ─► syntax.Parser ─► Ast ─► syntax.Translator ─► Hir
                                                         │
             literal extraction (prefix / suffix / inner) ◄┤
                                                         ▼
                                         nfa.Compiler ─► Thompson NFA (bytes)
                                                         │
            ┌───────────────┬──────────────┬─────────────┼──────────────┐
            ▼               ▼              ▼             ▼              ▼
         PikeVM     BoundedBacktracker  OnePass DFA  Lazy DFA      Full DFA
     (always works)  (small inputs)   (anchored caps) (hybrid)   (AOT/comptime)
            └───────────────┴──────────────┴─────────────┴──────────────┘
                                         ▼
                 meta.Regex: picks a strategy per pattern + prefilter
```

| Module (planned)    | Job                                                        | Learned from                     |
|---------------------|------------------------------------------------------------|----------------------------------|
| `src/syntax/`       | Parse to AST with spans, translate to HIR, Unicode classes | `regex-syntax`                   |
| `src/unicode/`      | Generated UCD tables: classes, scripts, case folding       | `regex-syntax/unicode_tables`    |
| `src/literal/`      | Extract literal sequences from HIR                         | `regex-syntax::hir::literal`     |
| `src/nfa/`          | Thompson NFA over bytes, UTF-8 range compiler              | `regex-automata::nfa::thompson`  |
| `src/engine/`       | PikeVM, backtracker, one-pass, lazy DFA, dense/sparse DFA  | `regex-automata`                 |
| `src/prefilter/`    | `memchr`, `memmem`, Teddy, Aho-Corasick                    | `memchr`, `aho-corasick`, Hyperscan FDR/Teddy |
| `src/meta/`         | Strategy selection, public `Regex` type                    | `regex-automata::meta`           |
| `src/set/`          | Multi-pattern matching with pattern IDs                    | `RegexSet`, Hyperscan databases  |
| `src/stream/`       | Streaming / vectored scan with saved state                 | Hyperscan stream & vectored mode |
| `src/root.zig`      | Public API surface only                                    | —                                |

### Design rules

- **Immutable regex, mutable cache.** A compiled `Regex` is read-only and safe
  to share between threads. Per-search mutable state lives in a `Cache`
  (Rust) / scratch (Hyperscan) that the caller owns. One cache per thread.
- **Pattern IDs from day one.** Every NFA state, match and DFA match state
  carries a `PatternID`, even for a single pattern. Multi-pattern support must
  not need a rewrite.
- **Bytes inside, UTF-8 at the edge.** Engines match bytes. Unicode classes
  compile to UTF-8 byte-range automata. A `bytes` mode allows invalid UTF-8
  input and byte-level classes.
- **Match semantics are explicit.** `MatchKind.leftmost_first` (Perl, default)
  and `MatchKind.all` (Hyperscan-style overlapping / every match end).
- **Every engine is optional; PikeVM is not.** All faster engines can give up
  (cache thrash, input too long, unsupported feature) and fall back. Fallbacks
  must give the same answer.
- **Resource limits are config, not crashes.** Nesting depth, NFA size, DFA
  cache size and full-DFA size have limits in `Config`. Going over returns an
  error.
- **Comptime is a feature.** A pattern known at compile time can be compiled
  at comptime into a specialized matcher. This is Zig's edge over Rust here.

## Conventions

- Target Zig version: the one in `build.zig.zon` (`minimum_zig_version`).
  Local toolchain is currently `0.18.0-dev`. Std APIs move between dev
  releases. Check the installed std source (`zig env` → `lib_dir`) before
  using an API from memory. For current Zig language and std usage, see
  [ziglang.in](https://ziglang.in). If it disagrees with the installed std
  source, the installed source wins.
- Every function that allocates takes an `std.mem.Allocator`. Free what you
  allocate. Tests use `std.testing.allocator` so leaks fail the test.
- No `catch unreachable` on fallible paths that user input can reach.
- Use `@Vector` for SIMD with a scalar fallback. Gate it at comptime on the
  target's features. Never assume x86.
- Public types and functions get `///` doc comments. Comments say *why*, not
  *what*.
- Prior art is MIT/Apache (Rust crates) and BSD (Hyperscan/Vectorscan). Study
  the designs. If code is ported closely, credit the source in a comment and
  keep the license notice in `THIRD_PARTY.md`.

## Testing

- **Correctness oracle:** the Rust `regex` TOML test suite
  (`testdata/*.toml` in `regex-automata`). Vendor it under `testdata/` and run
  it against every engine.
- **Cross-engine agreement:** every engine must return the same matches and
  captures as the PikeVM for the same input. Test this with property tests and
  `zig build test --fuzz`.
- **Parser fuzzing:** random patterns must produce a valid regex or a clean
  error. They must never panic, leak or loop.
- **Benchmarks:** `zig build bench`. Later, a [rebar](https://github.com/BurntSushi/rebar)
  engine definition, so results compare directly with Rust, PCRE2, RE2 and
  Hyperscan.
- Run the thing. A passing build is not proof that a feature works. Show test
  output when you claim a feature is done.

## Commands (once scaffolded)

`zig build` · `zig build test` · `zig build test --fuzz` · `zig build bench` ·
`zig build gen-unicode` (regenerate tables from UCD; commit the output).

## Roadmap rules — todo.md

- `todo.md` lists **core features only**, in build order. It is not a bug
  tracker. Do not add bugs, regressions or investigation notes to it.
- Tick an item (`[x]`) only when it is implemented, tested, and the tests were
  run.
- Work top to bottom. A later item may depend on any earlier item.
