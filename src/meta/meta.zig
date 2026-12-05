//! The meta engine: one regex, several engines, one answer.
//!
//! It builds every engine that applies to the pattern and routes each
//! search to the fastest one that can answer it:
//!
//! * Match bounds come from the lazy DFA (forward scan for the end, reverse
//!   scan for the start). If it quits or gives up, an NFA engine answers.
//! * Capture groups come from the one-pass DFA when the search is anchored
//!   and the regex is one-pass. Otherwise the lazy DFA first finds the match
//!   bounds, and an NFA engine then reports the groups inside those bounds
//!   only, anchored: the bounded backtracker if the span is small enough,
//!   else the PikeVM.
//! * The PikeVM answers everything else. It always works.
//!
//! Literals speed this up. Every match must start with one of the
//! pattern's prefix literals, so the lazy DFA jumps straight to the next
//! literal (found with SIMD `memchr`, `memmem`, Teddy or Aho-Corasick)
//! whenever nothing is in progress. If the pattern *is* a plain literal
//! (or a set of them) with no groups or assertions, the literal search
//! alone answers.
//!
//! When there is no fast prefix literal, three "reverse" strategies can
//! wrap the engines above (the "core") for unanchored searches. They are
//! tried in this order, and the first that applies is used:
//!
//! * **Reverse anchored**: every match ends at the end of the haystack
//!   (`\w+$`). One reverse lazy DFA scan from the end finds the start.
//! * **Reverse suffix**: every match ends with one literal (`\w+\s+Holmes`).
//!   Find it with a fast literal search, scan backwards from it for the
//!   start, then forwards from the start for the end.
//! * **Reverse inner**: every match contains a literal after its first part
//!   (`\w+\s+Holmes\s+\w+`). Find it, scan backwards with a reverse DFA of
//!   the part before it for the start, then forwards for the end.
//!
//! Reverse suffix and reverse inner report the first literal candidate that
//! confirms, so they are only used when the HIR proves that no earlier
//! match can be confirmed from a later candidate (`reverse_suffix.zig`,
//! `reverse_inner.zig`, `prefix.zig`). They also stop when they would
//! re-scan bytes for a later candidate, which could take quadratic time,
//! and run the core search instead. If a lazy DFA gives up or quits, the
//! NFA engines answer, as in the core.
//!
//! Every engine gives the same answers (the test suite checks this), so
//! the choice only affects speed.
//!
//! Follows `regex-automata::meta::strategy` (`Core`, `ReverseAnchored`,
//! `ReverseSuffix`, `ReverseInner`) (MIT/Apache-2.0).

const std = @import("std");
const core = @import("../core.zig");
const syntax = @import("../syntax/syntax.zig");
const nfa_mod = @import("../nfa/nfa.zig");
const pikevm_mod = @import("../engine/pikevm.zig");
const backtrack_mod = @import("../engine/backtrack.zig");
const onepass_mod = @import("../engine/onepass.zig");
const lazy_mod = @import("../engine/lazy.zig");
const literal = @import("../literal/literal.zig");
const Prefilter = @import("../prefilter/prefilter.zig").Prefilter;
const PrefilterState = @import("../prefilter/prefilter.zig").PrefilterState;
const reverse_suffix = @import("reverse_suffix.zig");
const reverse_inner = @import("reverse_inner.zig");
const overlapping = @import("overlapping.zig");

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const Input = core.Input;
const Match = core.Match;
const PatternID = core.PatternID;
const Slot = ?usize;
const HalfMatch = core.HalfMatch;

/// Engine and strategy settings of the meta engine. `Regex` sets the
/// first four from `Options`; the rest are for tuning and for tests that
/// force each fallback.
pub const Config = struct {
    match_kind: core.MatchKind = .leftmost_first,
    utf8: bool = true,
    line_terminator: u8 = '\n',
    /// Limit on the forward NFA's memory. The reverse NFA gets the same.
    nfa_size_limit: ?usize = 10 * (1 << 20),
    /// Cache budget of each lazy DFA (forward and reverse).
    lazy_cache_capacity: usize = 2 * (1 << 20),
    /// Raise a too-small `lazy_cache_capacity` to the minimum instead of
    /// not building the lazy DFA.
    lazy_skip_cache_capacity_check: bool = false,
    /// Visited-set budget of the bounded backtracker.
    backtrack_visited_capacity: usize = 256 * (1 << 10),
    /// One-pass DFAs over this size are not built.
    onepass_size_limit: usize = 1 << 20,
    /// Engine switches, mostly for testing the fallbacks.
    use_prefilter: bool = true,
    use_lazy: bool = true,
    use_onepass: bool = true,
    use_backtrack: bool = true,
    /// Strategy switches (see the module doc). Off means the core answers.
    use_reverse_anchored: bool = true,
    use_reverse_suffix: bool = true,
    use_reverse_inner: bool = true,
};

pub const BuildError = nfa_mod.Error;

/// One match reported by `Meta.scan`.
pub const ScanMatch = struct {
    pattern: PatternID,
    /// The leftmost start of a match ending at `end`, when asked for.
    start: ?usize,
    end: usize,
};

/// What a `scan` callback wants next.
pub const ScanAction = enum { @"continue", stop };

/// Whether `scan` reports match starts. Finding a start costs a reverse
/// scan per match, so it is off unless asked for.
pub const StartMode = enum { none, leftmost };

/// Where an overlapping search is between calls of `searchOverlapping`.
/// Start each search with `.{}`; keep the same input and cache.
pub const OverlappingState = struct {
    started: bool = false,
    done: bool = false,
    /// The NFA simulation answers (no lazy DFA, or it failed).
    use_sim: bool = false,
    dfa: lazy_mod.OverlappingState = .{},
    sim: overlapping.SimState = .{},
    /// The last end reported and how many matches ended there.
    reported_end: ?usize = null,
    reported_count: usize = 0,
    /// When the simulation takes over mid-search it re-runs from the
    /// start: it skips ends below `resume_end` and the first
    /// `resume_skip` matches at `resume_end` (already reported).
    resume_end: usize = 0,
    resume_skip: usize = 0,
    /// The start of the last match when the simulation found it for
    /// free (`MatchKind.all` only).
    last_start: ?usize = null,
    /// Bytes the reverse searches for match starts have covered.
    rev_scanned: usize = 0,
};

/// Where a `searchOverlappingSpan` iteration is between calls.
pub const OverlappingSpanState = struct {
    ends: OverlappingState = .{},
    /// The match end whose starts are being reported.
    end: ?HalfMatch = null,
    rev: lazy_mod.OverlappingState = .{},
    /// The reverse DFA failed: starts come from `matchesExactly`.
    brute: bool = false,
    starts_done: bool = false,
    last_start: ?usize = null,
};

/// Which engine answered a search. For tests and diagnostics. The
/// `reverse_*` kinds mean that strategy's lazy DFA scans found the match
/// bounds (or proved there is none) without another engine. `nfa_sim` is
/// the NFA simulation behind overlapping searches (`overlapping.zig`).
pub const EngineKind = enum { pikevm, backtrack, onepass, lazy, literal, reverse_anchored, reverse_suffix, reverse_inner, nfa_sim };

/// The search strategy a `Meta` chose when it was built.
pub const StrategyKind = enum { core, reverse_anchored, reverse_suffix, reverse_inner };

const Strategy = union(StrategyKind) {
    core,
    reverse_anchored,
    /// Finds the suffix literal.
    reverse_suffix: Prefilter,
    reverse_inner: ReverseInner,
};

const ReverseInner = struct {
    /// Finds the inner literal.
    preinner: Prefilter,
    /// Reverse NFA of the regex before the inner literal.
    nfarev: NFA,
    /// Reverse lazy DFA of `nfarev`.
    dfa: lazy_mod.LazyDFA,
};

/// A fast path gave up: `quadratic` means "run the core search", `fail`
/// (a lazy DFA quit or gave up) means "run the NFA engines". `ineffective`
/// means the strategy's literal occurs so often that its prefilter is not
/// worth calling (see `PrefilterState`): run the core search.
const Retry = error{ Quadratic, Fail, Ineffective };

fn retryFrom(e: lazy_mod.LimitedError) Retry {
    return switch (e) {
        error.Quadratic => error.Quadratic,
        else => error.Fail,
    };
}

/// The meta engine: one compiled pattern set and every engine that can
/// search it. Each search picks a strategy and engine (see the module
/// doc); fallbacks give the same answer. Immutable after `create`.
pub const Meta = struct {
    gpa: Allocator,
    config: Config,
    nfa: NFA,
    nfarev: ?NFA,
    pikevm: pikevm_mod.PikeVM,
    backtrack: ?backtrack_mod.BoundedBacktracker,
    onepass: ?onepass_mod.DFA,
    lazy: ?lazy_mod.LazyRegex,
    /// Finds candidate match starts from the prefix literals.
    prefilter: ?Prefilter,
    /// The prefilter's matches *are* the regex's matches.
    pure_literal: bool,
    /// How unanchored searches run. Chosen once, in `create`.
    strategy: Strategy,

    /// Build every engine for `hirs`. The result holds pointers to itself,
    /// so it is heap-allocated; free it with `destroy`.
    pub fn create(gpa: Allocator, hirs: []const syntax.Hir, config: Config) BuildError!*Meta {
        const self = try gpa.create(Meta);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .config = config,
            .nfa = try nfa_mod.compile(gpa, hirs, .{
                .utf8 = config.utf8,
                .line_terminator = config.line_terminator,
                .size_limit = config.nfa_size_limit,
            }),
            .nfarev = null,
            .pikevm = undefined,
            .backtrack = null,
            .onepass = null,
            .lazy = null,
            .prefilter = null,
            .pure_literal = false,
            .strategy = .core,
        };
        errdefer self.nfa.deinit();
        self.pikevm = .{ .nfa = &self.nfa, .match_kind = config.match_kind };

        // The backtracker is leftmost-first only.
        if (config.use_backtrack and config.match_kind == .leftmost_first) {
            self.backtrack = .{ .nfa = &self.nfa, .config = .{ .visited_capacity = config.backtrack_visited_capacity } };
        }

        // A one-pass DFA only pays off when there are groups to report.
        // Not every regex is one-pass; a build failure just means "no".
        if (config.use_onepass and self.hasExplicitGroups()) {
            self.onepass = onepass_mod.DFA.build(gpa, &self.nfa, .{
                .match_kind = config.match_kind,
                .starts_for_each_pattern = true,
                .size_limit = config.onepass_size_limit,
            }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        }
        errdefer if (self.onepass) |*op| op.deinit();

        if (config.use_prefilter and !self.nfa.always_anchored) {
            try self.buildPrefilter(hirs);
        }
        errdefer if (self.prefilter) |*p| p.deinit(gpa);

        if (config.use_lazy) {
            self.nfarev = nfa_mod.compile(gpa, hirs, .{
                .reverse = true,
                .which_captures = .none,
                .utf8 = config.utf8,
                .line_terminator = config.line_terminator,
                .size_limit = config.nfa_size_limit,
            }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (self.nfarev) |*rev| {
                self.lazy = lazy_mod.LazyRegex.init(&self.nfa, rev, .{
                    .match_kind = config.match_kind,
                    .cache_capacity = config.lazy_cache_capacity,
                    .skip_cache_capacity_check = config.lazy_skip_cache_capacity_check,
                }) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CacheTooSmall => null,
                };
            }
        }
        errdefer if (self.nfarev) |*rev| rev.deinit();

        try self.chooseStrategy(hirs);
        return self;
    }

    /// Rust's `strategy::new` after the `Pre` check: reverse anchored, then
    /// reverse suffix, then reverse inner, else core. Every reverse
    /// strategy needs the lazy DFA, since only DFAs scan backwards.
    fn chooseStrategy(self: *Meta, hirs: []const syntax.Hir) BuildError!void {
        if (self.pure_literal or self.lazy == null or hirs.len == 0) return;
        const config = self.config;
        const anchored_start = self.nfa.always_anchored;

        // Anchored at both ends: the core search is anchored already.
        if (config.use_reverse_anchored and isAlwaysAnchoredEnd(hirs) and !anchored_start) {
            self.strategy = .reverse_anchored;
            return;
        }
        // Both literal strategies encode leftmost-first semantics, assume
        // unanchored searches, and are pointless next to a fast prefix
        // prefilter.
        if (!config.use_prefilter or config.match_kind != .leftmost_first or anchored_start) return;
        if (self.prefilter) |*p| if (p.isFast()) return;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        if (config.use_reverse_suffix) {
            if (try self.buildReverseSuffix(arena.allocator(), hirs)) |pre| {
                self.strategy = .{ .reverse_suffix = pre };
                return;
            }
        }
        if (config.use_reverse_inner) try self.buildReverseInner(arena.allocator(), hirs);
    }

    fn isAlwaysAnchoredEnd(hirs: []const syntax.Hir) bool {
        for (hirs) |*h| if (!h.props.look_set_suffix.contains(.end)) return false;
        return true;
    }

    /// A fast prefilter for the longest common suffix of every match, if
    /// it is safe to report the first candidate that confirms.
    fn buildReverseSuffix(self: *Meta, arena: Allocator, hirs: []const syntax.Hir) BuildError!?Prefilter {
        const gpa = self.gpa;
        var seq = literal.Seq.empty();
        defer seq.deinit(gpa);
        const ex: literal.Extractor = .{ .kind = .suffix };
        for (hirs) |*h| {
            var one = try ex.extract(gpa, h);
            defer one.deinit(gpa);
            try seq.unionWith(gpa, &one);
        }
        try seq.optimizeForSuffixByPreference(gpa);
        const lcs = seq.longestCommonSuffix() orelse return null;
        if (lcs.len == 0) return null;
        var pre = (Prefilter.init(gpa, &.{lcs}, self.config.match_kind) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        }) orelse return null;
        errdefer pre.deinit(gpa);
        if (!pre.isFast() or !try reverse_suffix.hasNoEarlierMatch(arena, hirs, lcs)) {
            pre.deinit(gpa);
            return null;
        }
        return pre;
    }

    /// An inner-literal prefilter and a reverse lazy DFA for the regex
    /// before the literal, if it is safe to report the first candidate
    /// that confirms. Sets `self.strategy` on success.
    fn buildReverseInner(self: *Meta, arena: Allocator, hirs: []const syntax.Hir) BuildError!void {
        const gpa = self.gpa;
        var inner = (try reverse_inner.InnerPrefilter.init(gpa, arena, hirs)) orelse return;
        errdefer inner.pre.deinit(gpa);
        if (!reverse_inner.hasNoEarlierMatch(&inner.prefix, inner.literals)) {
            inner.pre.deinit(gpa);
            return;
        }
        var nfarev = nfa_mod.compile(gpa, &.{inner.prefix}, .{
            .reverse = true,
            .which_captures = .none,
            .utf8 = self.config.utf8,
            .line_terminator = self.config.line_terminator,
            .size_limit = self.config.nfa_size_limit,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                inner.pre.deinit(gpa);
                return;
            },
        };
        errdefer nfarev.deinit();
        self.strategy = .{ .reverse_inner = .{ .preinner = inner.pre, .nfarev = nfarev, .dfa = undefined } };
        const ri = &self.strategy.reverse_inner;
        // The DFA points at the NFA, so build it where the NFA now lives.
        ri.dfa = lazy_mod.LazyDFA.init(&ri.nfarev, .{
            // The reverse scan wants the match start furthest back.
            .match_kind = .all,
            .cache_capacity = self.config.lazy_cache_capacity,
            .skip_cache_capacity_check = self.config.lazy_skip_cache_capacity_check,
        }) catch |e| {
            self.strategy = .core;
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CacheTooSmall => {
                    nfarev.deinit();
                    inner.pre.deinit(gpa);
                    return;
                },
            }
        };
    }

    /// The strategy chosen at build time.
    pub fn strategyKind(self: *const Meta) StrategyKind {
        return self.strategy;
    }

    /// Free the engines and the meta engine itself.
    pub fn destroy(self: *Meta) void {
        switch (self.strategy) {
            .core, .reverse_anchored => {},
            .reverse_suffix => |*p| p.deinit(self.gpa),
            .reverse_inner => |*ri| {
                ri.preinner.deinit(self.gpa);
                ri.nfarev.deinit();
            },
        }
        if (self.prefilter) |*p| p.deinit(self.gpa);
        if (self.onepass) |*op| op.deinit();
        if (self.nfarev) |*rev| rev.deinit();
        self.nfa.deinit();
        self.gpa.destroy(self);
    }

    /// Prefix literals of every pattern, as in Rust's
    /// `util::prefilter::prefixes` and `Pre::from_prefixes`.
    fn buildPrefilter(self: *Meta, hirs: []const syntax.Hir) Allocator.Error!void {
        const gpa = self.gpa;
        var seq = literal.Seq.empty();
        defer seq.deinit(gpa);
        const ex: literal.Extractor = .{ .kind = .prefix };
        for (hirs) |*h| {
            var one = try ex.extract(gpa, h);
            defer one.deinit(gpa);
            try seq.unionWith(gpa, &one);
        }
        switch (self.config.match_kind) {
            .all => {
                seq.sort();
                seq.dedup(gpa);
            },
            .leftmost_first => try seq.optimizeForPrefixByPreference(gpa),
        }
        const bytes = (try seq.literalBytes(gpa)) orelse return;
        defer gpa.free(bytes);
        const pre = Prefilter.init(gpa, bytes, self.config.match_kind) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // No usable literal searcher: search without one.
            else => return,
        };
        self.prefilter = pre orelse return;
        self.pure_literal = seq.isExact() and hirs.len == 1 and
            hirs[0].props.explicit_captures_len == 0 and
            hirs[0].props.look_set.isEmpty() and
            self.config.match_kind == .leftmost_first;
    }

    fn hasExplicitGroups(self: *const Meta) bool {
        return self.nfa.group_info.slot_len > self.nfa.group_info.implicitSlotLen();
    }

    /// Pattern and group metadata (group counts, names, slots).
    pub fn groupInfo(self: *const Meta) *const nfa_mod.GroupInfo {
        return &self.nfa.group_info;
    }

    /// Make the scratch memory of every engine. One cache per thread.
    pub fn createCache(self: *const Meta, gpa: Allocator) Allocator.Error!Cache {
        var c: Cache = .{ .gpa = gpa, .pikevm = try self.pikevm.createCache(gpa) };
        errdefer c.deinit();
        if (self.backtrack) |*bt| c.backtrack = try bt.createCache(gpa);
        if (self.onepass) |*op| c.onepass = try op.createCache(gpa);
        if (self.lazy) |*lz| c.lazy = try lz.createCache(gpa);
        if (self.strategy == .reverse_inner) c.revinner = try self.strategy.reverse_inner.dfa.createCache(gpa);
        c.slots = try gpa.alloc(Slot, self.nfa.group_info.implicitSlotLen());
        c.sim = try overlapping.SimCache.init(gpa, &self.nfa);
        c.pattern_starts = try gpa.alloc(?usize, self.nfa.patternLen());
        return c;
    }

    // ---- engine selection ------------------------------------------------

    fn onepassFor(self: *const Meta, input: Input) ?*const onepass_mod.DFA {
        const op = if (self.onepass) |*op| op else return null;
        if (!input.anchored.isAnchored() and !self.nfa.always_anchored) return null;
        return op;
    }

    fn backtrackFor(self: *const Meta, input: Input) ?*const backtrack_mod.BoundedBacktracker {
        const bt = if (self.backtrack) |*bt| bt else return null;
        // The backtracker always finds the leftmost-first match; it can't
        // stop at the earliest match end.
        if (input.earliest) return null;
        if (input.span.len() > bt.maxHaystackLen()) return null;
        return bt;
    }

    // ---- searches --------------------------------------------------------

    fn prefilterPtr(self: *const Meta) ?*const Prefilter {
        return if (self.prefilter) |*p| p else null;
    }

    /// A pure-literal regex: the literal search is the whole answer.
    fn searchLiteral(self: *const Meta, cache: *Cache, input: Input) ?Match {
        cache.last_engine = .literal;
        if (input.isDone()) return null;
        const p = &self.prefilter.?;
        const sp = switch (input.anchored) {
            .no => p.find(input.haystack, input.span),
            .yes => p.prefix(input.haystack, input.span),
            .pattern => |pid| if (pid == 0) p.prefix(input.haystack, input.span) else null,
        } orelse return null;
        return .{ .pattern = 0, .span = sp };
    }

    /// The leftmost match.
    pub fn search(self: *const Meta, cache: *Cache, input: Input) ?Match {
        // A literal search reports the leftmost-first literal, not the
        // earliest match end, so `earliest` searches use the engines.
        if (self.pure_literal and !input.earliest) return self.searchLiteral(cache, input);
        cache.last_strategy = .core;
        // The reverse strategies assume unanchored searches (as in Rust).
        // An `earliest` search reports the first match end the core sees;
        // a reverse strategy would see different ones, so it is left out.
        // (Rust's meta tests skip `earliest` searches for this reason.)
        if (input.anchored.isAnchored() or input.earliest) return self.coreSearch(cache, input);
        return switch (self.strategy) {
            .core => self.coreSearch(cache, input),
            .reverse_anchored => self.reverseAnchoredSearch(cache, input),
            .reverse_suffix => |*pre| self.reverseSuffixSearch(cache, input, pre),
            .reverse_inner => |*ri| self.reverseInnerSearch(cache, input, ri),
        };
    }

    /// Whether anything in `input` matches. Stops at the first match end.
    pub fn isMatch(self: *const Meta, cache: *Cache, input: Input) bool {
        const in = input.withEarliest(true);
        if (self.pure_literal) return self.searchLiteral(cache, in) != null;
        cache.last_strategy = .core;
        if (in.anchored.isAnchored()) return self.coreIsMatch(cache, in);
        return switch (self.strategy) {
            .core => self.coreIsMatch(cache, in),
            .reverse_anchored => self.reverseAnchoredIsMatch(cache, in),
            .reverse_suffix => |*pre| self.reverseSuffixIsMatch(cache, in, pre),
            .reverse_inner => |*ri| self.reverseInnerIsMatch(cache, in, ri),
        };
    }

    /// Fill `slots` (implicit-first layout; any length) for the leftmost
    /// match and return its pattern. With no match, every slot is null:
    /// engines may leave partial positions behind (e.g. an empty match the
    /// PikeVM rejected inside a UTF-8 sequence), and callers must not see
    /// them.
    pub fn searchSlots(self: *const Meta, cache: *Cache, input: Input, slots: []Slot) ?PatternID {
        const pid = self.searchSlotsImp(cache, input, slots);
        if (pid == null) @memset(slots, null);
        return pid;
    }

    fn searchSlotsImp(self: *const Meta, cache: *Cache, input: Input, slots: []Slot) ?PatternID {
        if (!self.isCaptureSearchNeeded(slots.len)) {
            const m = self.search(cache, input) orelse return null;
            copyMatchToSlots(m, slots);
            return m.pattern;
        }
        cache.last_strategy = .core;
        if (input.anchored.isAnchored() or input.earliest) return self.coreSearchSlots(cache, input, slots);
        return switch (self.strategy) {
            .core => self.coreSearchSlots(cache, input, slots),
            .reverse_anchored => self.reverseAnchoredSearchSlots(cache, input, slots),
            .reverse_suffix => |*pre| self.reverseSuffixSearchSlots(cache, input, slots, pre),
            .reverse_inner => |*ri| self.reverseInnerSearchSlots(cache, input, slots, ri),
        };
    }

    /// Which patterns match anywhere in `input`.
    pub fn whichOverlappingMatches(self: *const Meta, cache: *Cache, input: Input, set: *core.PatternSet) void {
        if (self.pure_literal) {
            if (self.searchLiteral(cache, input) != null) set.insert(0);
            return;
        }
        // Every strategy uses the core here, as in Rust.
        cache.last_strategy = .core;
        if (self.lazy) |*lz| {
            const was_empty = set.isEmpty();
            if (lz.fwd.whichOverlappingMatches(&cache.lazy.?.fwd, input, set, self.prefilterPtr())) |_| {
                cache.last_engine = .lazy;
                return;
            } else |_| {
                // With `MatchKind.all` the DFA's partial set holds true
                // matches only and the PikeVM adds the rest. A
                // leftmost-first PikeVM stops starting threads once the set
                // is non-empty, so it must see the set as it came in.
                if (self.config.match_kind != .all and was_empty) set.clear();
            }
        }
        cache.last_engine = .pikevm;
        self.pikevm.whichOverlappingMatches(&cache.pikevm, input, set);
    }

    fn isCaptureSearchNeeded(self: *const Meta, slots_len: usize) bool {
        return slots_len > self.nfa.group_info.implicitSlotLen();
    }

    fn copyMatchToSlots(m: Match, slots: []Slot) void {
        const i = 2 * @as(usize, m.pattern);
        if (i < slots.len) slots[i] = m.span.start;
        if (i + 1 < slots.len) slots[i + 1] = m.span.end;
    }

    /// Groups of the match at `span`: an NFA engine searches only the
    /// match, anchored to its pattern.
    fn capturesIn(self: *const Meta, cache: *Cache, input: Input, span: core.Span, pid: PatternID, slots: []Slot) ?PatternID {
        return self.searchSlotsNofail(cache, input.withSpan(span).withAnchored(.{ .pattern = pid }), slots);
    }

    // ---- core ------------------------------------------------------------

    fn coreSearch(self: *const Meta, cache: *Cache, input: Input) ?Match {
        if (self.lazy) |*lz| {
            if (lz.search(&cache.lazy.?, input, self.prefilterPtr())) |m| {
                cache.last_engine = .lazy;
                return m;
            } else |_| {}
        }
        return self.searchNofail(cache, input);
    }

    /// `input.earliest` must be set.
    fn coreIsMatch(self: *const Meta, cache: *Cache, input: Input) bool {
        if (self.lazy) |*lz| {
            if (lz.isMatch(&cache.lazy.?, input, self.prefilterPtr())) |yes| {
                cache.last_engine = .lazy;
                return yes;
            } else |_| {}
        }
        return self.isMatchNofail(cache, input);
    }

    fn coreSearchSlots(self: *const Meta, cache: *Cache, input: Input, slots: []Slot) ?PatternID {
        if (self.onepassFor(input) != null) return self.searchSlotsNofail(cache, input, slots);
        const lz = if (self.lazy) |*lz| lz else return self.searchSlotsNofail(cache, input, slots);
        const m = (lz.search(&cache.lazy.?, input, self.prefilterPtr()) catch return self.searchSlotsNofail(cache, input, slots)) orelse return null;
        return self.capturesIn(cache, input, m.span, m.pattern, slots);
    }

    fn isMatchNofail(self: *const Meta, cache: *Cache, input: Input) bool {
        return self.searchSlotsNofail(cache, input.withEarliest(true), &.{}) != null;
    }

    // ---- reverse anchored --------------------------------------------------

    /// The start of the match ending at the end of the haystack.
    fn reverseAnchoredHalf(self: *const Meta, cache: *Cache, input: Input) lazy_mod.Error!?HalfMatch {
        // Every match ends at the end of the haystack (Rust checks this in
        // its `Regex` wrapper for every strategy).
        if (input.end() < input.haystack.len) return null;
        return self.lazy.?.rev.searchRev(&cache.lazy.?.rev, input.withAnchored(.yes));
    }

    fn reverseAnchoredSearch(self: *const Meta, cache: *Cache, input: Input) ?Match {
        const hm = self.reverseAnchoredHalf(cache, input) catch return self.searchNofail(cache, input);
        self.answered(cache, .reverse_anchored);
        const h = hm orelse return null;
        return .{ .pattern = h.pattern, .span = .{ .start = h.offset, .end = input.end() } };
    }

    fn reverseAnchoredIsMatch(self: *const Meta, cache: *Cache, input: Input) bool {
        const hm = self.reverseAnchoredHalf(cache, input) catch return self.isMatchNofail(cache, input);
        self.answered(cache, .reverse_anchored);
        return hm != null;
    }

    fn reverseAnchoredSearchSlots(self: *const Meta, cache: *Cache, input: Input, slots: []Slot) ?PatternID {
        const hm = self.reverseAnchoredHalf(cache, input) catch return self.searchSlotsNofail(cache, input, slots);
        self.answered(cache, .reverse_anchored);
        const h = hm orelse return null;
        return self.capturesIn(cache, input, .{ .start = h.offset, .end = input.end() }, h.pattern, slots);
    }

    // ---- reverse suffix ----------------------------------------------------

    /// The start of the leftmost match: the first suffix literal occurrence
    /// that a reverse scan confirms. `hasNoEarlierMatch` (checked at build
    /// time) makes that the leftmost match.
    fn reverseSuffixStart(self: *const Meta, cache: *Cache, input: Input, pre: *const Prefilter) Retry!?HalfMatch {
        const rev = &self.lazy.?.rev;
        const rcache = &cache.lazy.?.rev;
        var span = input.span;
        // Bytes below the previous candidate's end were scanned already.
        var min_start: usize = 0;
        const ps = &cache.suffix_pre;
        ps.begin(input.haystack, input.start());
        while (true) {
            if (!ps.isEffective()) return error.Ineffective;
            const lit = pre.find(input.haystack, span) orelse break;
            ps.update(lit.start - span.start);
            const revin = input.withAnchored(.yes).withSpan(.{ .start = input.start(), .end = lit.end });
            if (rev.searchRevLimited(rcache, revin, min_start) catch |e| return retryFrom(e)) |hm| return hm;
            if (span.start >= span.end) break;
            span.start = lit.start + 1;
            min_start = lit.end;
        }
        return null;
    }

    /// The end of the leftmost-first match that starts at `start`. A suffix
    /// match plus a reverse match imply a match, so null can't happen; it
    /// is treated as a failure all the same.
    fn forwardEnd(self: *const Meta, cache: *Cache, input: Input, start: HalfMatch) ?HalfMatch {
        const fwdin = input.withAnchored(.{ .pattern = start.pattern }).withSpan(.{ .start = start.offset, .end = input.end() });
        return self.lazy.?.fwd.searchFwd(&cache.lazy.?.fwd, fwdin, null) catch null;
    }

    fn reverseSuffixSearch(self: *const Meta, cache: *Cache, input: Input, pre: *const Prefilter) ?Match {
        const start = self.reverseSuffixStart(cache, input, pre) catch |e| return self.retry(cache, input, e);
        const s = start orelse {
            self.answered(cache, .reverse_suffix);
            return null;
        };
        // The suffix match need not be the end of the leftmost-first
        // match: `[a-z]+ing` on `tingling` must report all of it.
        const e = self.forwardEnd(cache, input, s) orelse return self.searchNofail(cache, input);
        self.answered(cache, .reverse_suffix);
        return .{ .pattern = s.pattern, .span = .{ .start = s.offset, .end = e.offset } };
    }

    fn reverseSuffixIsMatch(self: *const Meta, cache: *Cache, input: Input, pre: *const Prefilter) bool {
        const start = self.reverseSuffixStart(cache, input, pre) catch |e| return self.retryIsMatch(cache, input, e);
        self.answered(cache, .reverse_suffix);
        return start != null;
    }

    fn reverseSuffixSearchSlots(self: *const Meta, cache: *Cache, input: Input, slots: []Slot, pre: *const Prefilter) ?PatternID {
        const start = self.reverseSuffixStart(cache, input, pre) catch |e| return self.retrySlots(cache, input, slots, e);
        self.answered(cache, .reverse_suffix);
        const s = start orelse return null;
        return self.capturesIn(cache, input, .{ .start = s.offset, .end = input.end() }, s.pattern, slots);
    }

    // ---- reverse inner -----------------------------------------------------

    /// The leftmost match: for each inner literal candidate, a reverse scan
    /// of the prefix finds a start and a forward scan of the whole regex
    /// confirms it and finds the end.
    fn reverseInnerFull(self: *const Meta, cache: *Cache, input: Input, ri: *const ReverseInner) Retry!?Match {
        const fwd = &self.lazy.?.fwd;
        const fcache = &cache.lazy.?.fwd;
        const rcache = &cache.revinner.?;
        var span = input.span;
        // The reverse scan must not pass the previous candidate's end, and
        // a candidate must not start before the previous forward scan's
        // stop: either means re-scanning.
        var min_match_start: usize = 0;
        var min_pre_start: usize = 0;
        const ps = &cache.inner_pre;
        ps.begin(input.haystack, input.start());
        while (true) {
            if (!ps.isEffective()) return error.Ineffective;
            const lit = ri.preinner.find(input.haystack, span) orelse break;
            ps.update(lit.start - span.start);
            if (lit.start < min_pre_start) return error.Quadratic;
            const revin = input.withAnchored(.yes).withSpan(.{ .start = input.start(), .end = lit.start });
            const found = ri.dfa.searchRevLimited(rcache, revin, min_match_start) catch |e| return retryFrom(e);
            if (found) |s| {
                const fwdin = input.withAnchored(.{ .pattern = s.pattern }).withSpan(.{ .start = s.offset, .end = input.end() });
                switch (fwd.searchFwdStopAt(fcache, fwdin) catch return error.Fail) {
                    .stop => |at| {
                        min_pre_start = at;
                        span.start = lit.start + 1;
                    },
                    .match => |e| return .{ .pattern = s.pattern, .span = .{ .start = s.offset, .end = e.offset } },
                }
            }
            if (span.start >= span.end) break;
            span.start = lit.start + 1;
            min_match_start = lit.end;
        }
        return null;
    }

    fn reverseInnerSearch(self: *const Meta, cache: *Cache, input: Input, ri: *const ReverseInner) ?Match {
        const m = self.reverseInnerFull(cache, input, ri) catch |e| return self.retry(cache, input, e);
        self.answered(cache, .reverse_inner);
        return m;
    }

    fn reverseInnerIsMatch(self: *const Meta, cache: *Cache, input: Input, ri: *const ReverseInner) bool {
        const m = self.reverseInnerFull(cache, input, ri) catch |e| return self.retryIsMatch(cache, input, e);
        self.answered(cache, .reverse_inner);
        return m != null;
    }

    fn reverseInnerSearchSlots(self: *const Meta, cache: *Cache, input: Input, slots: []Slot, ri: *const ReverseInner) ?PatternID {
        const m = self.reverseInnerFull(cache, input, ri) catch |e| return self.retrySlots(cache, input, slots, e);
        self.answered(cache, .reverse_inner);
        const found = m orelse return null;
        return self.capturesIn(cache, input, found.span, found.pattern, slots);
    }

    // ---- overlapping searches ----------------------------------------------


    /// The next match end of an overlapping search: every end of every
    /// pattern, left to right (Hyperscan's block mode with
    /// `MatchKind.all`; Rust's overlapping semantics with
    /// `leftmost_first`). Null when there are no more. Several patterns
    /// ending at one position come in NFA priority order.
    pub fn searchOverlapping(self: *const Meta, cache: *Cache, input: Input, state: *OverlappingState) ?HalfMatch {
        const hm = self.overlappingNext(cache, input, state) orelse return null;
        if (state.reported_end == hm.offset) {
            state.reported_count += 1;
        } else {
            state.reported_end = hm.offset;
            state.reported_count = 1;
        }
        return hm;
    }

    fn overlappingNext(self: *const Meta, cache: *Cache, input: Input, state: *OverlappingState) ?HalfMatch {
        if (state.done) return null;
        cache.last_strategy = .core;
        if (!state.started) {
            state.started = true;
            state.use_sim = self.lazy == null;
        }
        if (!state.use_sim) {
            const lz = &self.lazy.?;
            if (lz.fwd.searchOverlappingFwd(&cache.lazy.?.fwd, input, &state.dfa, self.prefilterPtr())) |_| {
                cache.last_engine = .lazy;
                state.last_start = null;
                if (state.dfa.mat) |hm| return hm;
                state.done = true;
                return null;
            } else |_| switchToSim(state);
        }
        cache.last_engine = .nfa_sim;
        while (overlapping.next(&self.nfa, self.config.match_kind, &cache.sim.?, input, &state.sim)) |hit| {
            if (hit.end < state.resume_end) continue;
            if (hit.end == state.resume_end and state.resume_skip > 0) {
                state.resume_skip -= 1;
                continue;
            }
            state.last_start = if (self.config.match_kind == .all) hit.start else null;
            return .{ .pattern = hit.pattern, .offset = hit.end };
        }
        state.done = true;
        return null;
    }

    /// Hand the rest of the search to the NFA simulation. It restarts from
    /// the beginning (its thread sets can't be rebuilt from a DFA state)
    /// and skips what was reported.
    fn switchToSim(state: *OverlappingState) void {
        state.use_sim = true;
        state.sim = .{};
        state.resume_end = state.reported_end orelse 0;
        state.resume_skip = state.reported_count;
    }

    /// Reverse scans for starts may cover this many bytes before a
    /// `MatchKind.all` scan switches to the NFA simulation, which finds
    /// leftmost starts in linear time. Each reverse scan can cover the whole
    /// haystack, so without a budget the scan is quadratic.
    fn revBudget(input: Input) usize {
        return 8 * input.span.len() + (1 << 16);
    }

    /// The leftmost start of a match of `hm.pattern` that ends at
    /// `hm.offset` (Hyperscan's `HS_FLAG_SOM_LEFTMOST`): the smallest `s`
    /// in the search span such that `[s, hm.offset)` matches the pattern.
    /// `hm` must come from `searchOverlapping` with `state`.
    pub fn overlappingStart(self: *const Meta, cache: *Cache, input: Input, hm: HalfMatch, state: *OverlappingState) usize {
        if (state.last_start) |s| return s;
        if (self.lazy) |*lz| {
            const rin = input.withSpan(.{ .start = input.start(), .end = hm.offset }).withAnchored(.{ .pattern = hm.pattern }).withEarliest(false);
            if (lz.rev.searchRev(&cache.lazy.?.rev, rin)) |found| {
                if (found) |f| {
                    state.rev_scanned += hm.offset - f.offset + 1;
                    if (self.config.match_kind == .all and !state.use_sim and state.rev_scanned > revBudget(input)) switchToSim(state);
                    return f.offset;
                }
            } else |_| {}
        }
        // Slow but always right: the first start whose anchored search
        // reaches this end.
        var s = input.start();
        while (s < hm.offset) : (s += 1) {
            if (self.matchesExactly(cache, input, hm.pattern, s, hm.offset)) return s;
        }
        return hm.offset;
    }

    /// Whether pattern `pid` matches exactly `[s, e)` (looking around it in
    /// the haystack). A `MatchKind.all` PikeVM reports the last end it
    /// sees, which is `e` exactly when some match ends there.
    fn matchesExactly(self: *const Meta, cache: *Cache, input: Input, pid: PatternID, s: usize, e: usize) bool {
        const vm: pikevm_mod.PikeVM = .{ .nfa = &self.nfa, .match_kind = .all };
        const slots = cache.slots;
        @memset(slots, null);
        const in = input.withSpan(.{ .start = s, .end = e }).withAnchored(.{ .pattern = pid }).withEarliest(false);
        const got = vm.searchSlots(&cache.pikevm, in, slots) orelse return false;
        return got == pid and slots[2 * @as(usize, pid) + 1] == e;
    }


    /// The next span of an overlapping search: for each match end (as
    /// `searchOverlapping`), every start, right to left. This is what
    /// Rust's test suite checks for overlapping searches. It is quadratic
    /// in the worst case (`.*` matches every substring); prefer
    /// `searchOverlapping` and `overlappingStart` when one start will do.
    pub fn searchOverlappingSpan(self: *const Meta, cache: *Cache, input: Input, state: *OverlappingSpanState) ?Match {
        while (true) {
            if (state.end) |e| {
                if (self.nextStart(cache, input, e, state)) |s| {
                    return .{ .pattern = e.pattern, .span = .{ .start = s, .end = e.offset } };
                }
            }
            state.end = self.searchOverlapping(cache, input, &state.ends) orelse return null;
            state.rev = .{};
            state.brute = self.lazy == null;
            state.starts_done = false;
            state.last_start = null;
        }
    }

    fn nextStart(self: *const Meta, cache: *Cache, input: Input, e: HalfMatch, state: *OverlappingSpanState) ?usize {
        if (state.starts_done) return null;
        const rin = input.withSpan(.{ .start = input.start(), .end = e.offset }).withAnchored(.{ .pattern = e.pattern }).withEarliest(false);
        if (!state.brute) {
            if (self.lazy.?.rev.searchOverlappingRev(&cache.lazy.?.rev, rin, &state.rev)) |_| {
                const hm = state.rev.mat orelse {
                    state.starts_done = true;
                    return null;
                };
                state.last_start = hm.offset;
                return hm.offset;
            } else |_| state.brute = true;
        }
        var s: usize = if (state.last_start) |l| blk: {
            if (l == rin.start()) {
                state.starts_done = true;
                return null;
            }
            break :blk l - 1;
        } else e.offset;
        while (true) : (s -= 1) {
            if (self.matchesExactly(cache, input, e.pattern, s, e.offset)) {
                // The reverse DFA's rule for anchored searches (see
                // `LazyDFA.searchOverlappingRev`): a start inside a
                // codepoint ends the iteration.
                if (self.nfa.has_empty and self.nfa.utf8 and !input.isCharBoundary(s)) break;
                state.last_start = s;
                return s;
            }
            if (s == rin.start()) break;
        }
        state.starts_done = true;
        return null;
    }

    /// Report every match end in `input` to `callback`, Hyperscan style,
    /// until it returns `.stop`. Returns true if the callback stopped the
    /// scan. With `start_mode == .leftmost` each match also gets its
    /// leftmost start (`overlappingStart`).
    pub fn scan(self: *const Meta, cache: *Cache, input: Input, start_mode: StartMode, context: anytype, comptime callback: fn (@TypeOf(context), ScanMatch) ScanAction) bool {
        var state: OverlappingState = .{};
        while (self.searchOverlapping(cache, input, &state)) |hm| {
            const start: ?usize = switch (start_mode) {
                .none => null,
                .leftmost => self.overlappingStart(cache, input, hm, &state),
            };
            if (callback(context, .{ .pattern = hm.pattern, .start = start, .end = hm.offset }) == .stop) return true;
        }
        return false;
    }

    // ---- per-pattern searches ---------------------------------------------

    /// For every pattern, its leftmost-first match, as if the pattern had
    /// been compiled on its own: `out[pid]`, or null if it does not match.
    /// `out.len` must be at least the pattern count. One reverse scan finds
    /// every pattern's leftmost start; then one anchored search per
    /// matching pattern finds its end. Works with either `MatchKind`.
    pub fn searchEachPattern(self: *const Meta, cache: *Cache, input: Input, out: []?Match) void {
        const starts = self.patternStarts(cache, input);
        for (starts, 0..) |start, i| {
            out[i] = null;
            const s = start orelse continue;
            const pid: PatternID = @intCast(i);
            const slots = cache.slots;
            if (!self.leftmostFirstFrom(cache, input, pid, s, slots)) continue;
            out[i] = .{ .pattern = pid, .span = .{ .start = slots[2 * i].?, .end = slots[2 * i + 1].? } };
        }
    }

    /// Fill `slots` (implicit-first layout) with the leftmost-first match
    /// of pattern `pid` alone and its groups. False (every slot null) if
    /// it does not match.
    pub fn searchPatternSlots(self: *const Meta, cache: *Cache, input: Input, pid: PatternID, slots: []Slot) bool {
        @memset(slots, null);
        if (pid >= self.nfa.patternLen()) return false;
        const s = self.patternStarts(cache, input)[pid] orelse return false;
        return self.leftmostFirstFrom(cache, input, pid, s, slots);
    }

    /// The leftmost-first match of pattern `pid` alone, or null.
    pub fn searchPattern(self: *const Meta, cache: *Cache, input: Input, pid: PatternID) ?Match {
        const slots = cache.slots;
        if (!self.searchPatternSlots(cache, input, pid, slots)) return null;
        const i = 2 * @as(usize, pid);
        return .{ .pattern = pid, .span = .{ .start = slots[i].?, .end = slots[i + 1].? } };
    }

    /// The leftmost start of any match of each pattern, in
    /// `cache.pattern_starts`. A reverse DFA scan of the whole span with
    /// `MatchKind.all` reports every start of every pattern, right to left;
    /// the last one seen for a pattern is its leftmost. The NFA simulation
    /// (which tracks starts) is the fallback.
    fn patternStarts(self: *const Meta, cache: *Cache, input: Input) []?usize {
        const starts = cache.pattern_starts;
        @memset(starts, null);
        if (input.isDone()) return starts;
        switch (input.anchored) {
            .yes => {
                @memset(starts, input.start());
                return starts;
            },
            .pattern => |pid| {
                if (pid < starts.len) starts[pid] = input.start();
                return starts;
            },
            .no => {},
        }
        const in = input.withEarliest(false);
        if (self.lazy) |*lz| dfa: {
            var st: lazy_mod.OverlappingState = .{};
            while (true) {
                lz.rev.searchOverlappingRev(&cache.lazy.?.rev, in, &st) catch {
                    @memset(starts, null);
                    break :dfa;
                };
                const hm = st.mat orelse return starts;
                starts[hm.pattern] = hm.offset;
            }
        }
        var st: overlapping.SimState = .{};
        while (overlapping.next(&self.nfa, .all, &cache.sim.?, in, &st)) |hit| {
            if (starts[hit.pattern] == null or hit.start < starts[hit.pattern].?) starts[hit.pattern] = hit.start;
        }
        return starts;
    }

    /// The leftmost-first match of pattern `pid` starting at `s0` or, if
    /// none starts there, at the next position that has one.
    fn leftmostFirstFrom(self: *const Meta, cache: *Cache, input: Input, pid: PatternID, s0: usize, slots: []Slot) bool {
        var s = s0;
        while (true) {
            const in = input.withSpan(.{ .start = s, .end = input.end() }).withAnchored(.{ .pattern = pid }).withEarliest(false);
            @memset(slots, null);
            const got = if (self.config.match_kind == .leftmost_first)
                self.searchSlotsNofail(cache, in, slots)
            else blk: {
                // The engines of a `MatchKind.all` regex report the longest
                // match; a leftmost-first PikeVM over the same NFA does not.
                const vm: pikevm_mod.PikeVM = .{ .nfa = &self.nfa, .match_kind = .leftmost_first };
                cache.last_engine = .pikevm;
                break :blk vm.searchSlots(&cache.pikevm, in, slots);
            };
            if (got != null) return true;
            // `s0` comes from a scan that found a match starting there, so
            // this loop is a safety net, not the normal path.
            if (input.anchored.isAnchored() or s >= input.end()) return false;
            s += 1;
        }
    }

    // ---- fallbacks -------------------------------------------------------

    /// A strategy's own scans produced the answer (the bounds, or "none").
    fn answered(self: *const Meta, cache: *Cache, kind: StrategyKind) void {
        _ = self;
        cache.last_strategy = kind;
        cache.last_engine = switch (kind) {
            .core => .lazy,
            .reverse_anchored => .reverse_anchored,
            .reverse_suffix => .reverse_suffix,
            .reverse_inner => .reverse_inner,
        };
    }

    fn retry(self: *const Meta, cache: *Cache, input: Input, e: Retry) ?Match {
        return switch (e) {
            error.Quadratic => {
                cache.quadratic_retries += 1;
                return self.coreSearch(cache, input);
            },
            error.Ineffective => {
                cache.prefilter_retries += 1;
                return self.coreSearch(cache, input);
            },
            error.Fail => self.searchNofail(cache, input),
        };
    }

    fn retrySlots(self: *const Meta, cache: *Cache, input: Input, slots: []Slot, e: Retry) ?PatternID {
        return switch (e) {
            error.Quadratic => {
                cache.quadratic_retries += 1;
                return self.coreSearchSlots(cache, input, slots);
            },
            error.Ineffective => {
                cache.prefilter_retries += 1;
                return self.coreSearchSlots(cache, input, slots);
            },
            error.Fail => self.searchSlotsNofail(cache, input, slots),
        };
    }

    fn retryIsMatch(self: *const Meta, cache: *Cache, input: Input, e: Retry) bool {
        return switch (e) {
            error.Quadratic => {
                cache.quadratic_retries += 1;
                return self.isMatchNofail(cache, input);
            },
            error.Ineffective => {
                cache.prefilter_retries += 1;
                return self.coreIsMatch(cache, input);
            },
            error.Fail => self.isMatchNofail(cache, input),
        };
    }

    fn searchNofail(self: *const Meta, cache: *Cache, input: Input) ?Match {
        const slots = cache.slots;
        @memset(slots, null);
        const pid = self.searchSlotsNofail(cache, input, slots) orelse return null;
        const i = 2 * @as(usize, pid);
        return .{ .pattern = pid, .span = .{ .start = slots[i].?, .end = slots[i + 1].? } };
    }

    /// The NFA engines and the one-pass DFA never fail on their inputs.
    fn searchSlotsNofail(self: *const Meta, cache: *Cache, input: Input, slots: []Slot) ?PatternID {
        if (self.onepassFor(input)) |op| {
            if (op.searchSlots(&cache.onepass.?, input, slots)) |pid| {
                cache.last_engine = .onepass;
                return pid;
            } else |_| {}
        }
        if (self.backtrackFor(input)) |bt| {
            if (bt.searchSlots(&cache.backtrack.?, input, slots)) |pid| {
                cache.last_engine = .backtrack;
                return pid;
            } else |_| {}
        }
        cache.last_engine = .pikevm;
        return self.pikevm.searchSlots(&cache.pikevm, input, slots);
    }
};

/// Scratch memory for all engines. One per thread.
pub const Cache = struct {
    gpa: Allocator,
    pikevm: pikevm_mod.Cache,
    backtrack: ?backtrack_mod.Cache = null,
    onepass: ?onepass_mod.Cache = null,
    lazy: ?lazy_mod.LazyRegex.RegexCache = null,
    /// Implicit slots, for match-only searches by NFA engines.
    slots: []Slot = &.{},
    /// Reverse lazy DFA of the regex before the inner literal (reverse
    /// inner strategy only).
    revinner: ?lazy_mod.Cache = null,
    /// The engine that answered the last search.
    last_engine: EngineKind = .pikevm,
    /// The strategy whose fast path answered the last search; `core` when
    /// the core answered (also after a strategy fell back to it).
    last_strategy: StrategyKind = .core,
    /// How often a reverse strategy stopped to avoid quadratic re-scanning
    /// and ran the core search instead. Cumulative.
    quadratic_retries: usize = 0,
    /// How often a reverse strategy found its literal prefilter useless
    /// (candidates too dense) and ran the core search instead. Cumulative.
    prefilter_retries: usize = 0,
    /// Effectiveness of the reverse suffix / reverse inner literal searches
    /// in the current search. Per search, so here and not in `Meta`.
    suffix_pre: PrefilterState = .{},
    inner_pre: PrefilterState = .{},
    /// NFA simulation for overlapping searches (`overlapping.zig`).
    sim: ?overlapping.SimCache = null,
    /// Leftmost start of each pattern (`searchEachPattern`).
    pattern_starts: []?usize = &.{},

    /// Free the cache's memory.
    pub fn deinit(self: *Cache) void {
        self.pikevm.deinit();
        if (self.backtrack) |*c| c.deinit();
        if (self.onepass) |*c| c.deinit();
        if (self.lazy) |*c| c.deinit();
        if (self.revinner) |*c| c.deinit();
        if (self.sim) |*c| c.deinit(self.gpa);
        self.gpa.free(self.slots);
        self.gpa.free(self.pattern_starts);
    }

    /// Whether the prefix prefilter of the core lazy DFA is still in use
    /// in the current search (false once judged useless).
    pub fn prefixPrefilterActive(self: *Cache) bool {
        const l = if (self.lazy) |*l| l else return false;
        return !l.fwd.pre_state.inert;
    }
};

const testing = std.testing;

fn testMeta(gpa: Allocator, pattern: []const u8, config: Config) !*Meta {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const h = try syntax.parse(arena.allocator(), pattern, .{}, null);
    return Meta.create(gpa, &.{h}, config);
}

test "meta routes to the right engine" {
    const gpa = testing.allocator;
    // The core only: with the default config this regex uses the reverse
    // suffix strategy (see below).
    const m = try testMeta(gpa, "(\\w+)@(\\w+)\\.com", .{ .use_reverse_suffix = false, .use_reverse_inner = false });
    defer m.destroy();
    var cache = try m.createCache(gpa);
    defer cache.deinit();
    const hay = "mail bob@example.com now";

    // Bounds only: the lazy DFA.
    const found = m.search(&cache, Input.init(hay)).?;
    try testing.expectEqual(core.Span{ .start = 5, .end = 20 }, found.span);
    try testing.expectEqual(EngineKind.lazy, cache.last_engine);

    // Groups, unanchored: lazy DFA for bounds, then an NFA engine on the
    // match only.
    var slots: [6]Slot = @splat(null);
    try testing.expectEqual(@as(?PatternID, 0), m.searchSlots(&cache, Input.init(hay), &slots));
    try testing.expectEqual(@as(?usize, 8), slots[3]);
    try testing.expect(cache.last_engine == .onepass or cache.last_engine == .backtrack);

    // Non-ASCII text with a Unicode \w: the DFA can still run (no \b);
    // a Unicode \b makes it quit, and the PikeVM or backtracker answers.
    const wb = try testMeta(gpa, "\\bé\\w+\\b", .{});
    defer wb.destroy();
    var c2 = try wb.createCache(gpa);
    defer c2.deinit();
    const r = wb.search(&c2, Input.init("un été chaud")).?;
    try testing.expectEqual(core.Span{ .start = 3, .end = 8 }, r.span);
    try testing.expect(c2.last_engine != .lazy);
}

test {
    _ = @import("prefix.zig");
    _ = reverse_suffix;
    _ = reverse_inner;
}

fn expectStrategy(want: StrategyKind, patterns: []const []const u8, config: Config) !void {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const hirs = try arena.allocator().alloc(syntax.Hir, patterns.len);
    for (patterns, hirs) |p, *h| h.* = try syntax.parse(arena.allocator(), p, .{}, null);
    const m = try Meta.create(gpa, hirs, config);
    defer m.destroy();
    testing.expectEqual(want, m.strategyKind()) catch |e| {
        std.debug.print("patterns {any}: got strategy {s} (pure literal: {}), want {s}\n", .{ patterns, @tagName(m.strategyKind()), m.pure_literal, @tagName(want) });
        return e;
    };
    // Every strategy builds and frees its caches.
    var c = try m.createCache(gpa);
    c.deinit();
}

test "strategy selection follows Rust's strategy::new" {
    // Rust's `meta::strategy::tests`, plus a few of our own.
    const ra = StrategyKind.reverse_anchored;
    const rs = StrategyKind.reverse_suffix;
    const ri = StrategyKind.reverse_inner;
    const co = StrategyKind.core;
    const cases = [_]struct { StrategyKind, []const u8 }{
        .{ ra, "\\w+Holmes$" },
        .{ ra, "\\d+$" },
        .{ ra, "\\w+$" },
        .{ ra, "foo\\w+$" },
        .{ co, "^\\w+Holmes$" },

        .{ rs, "\\d+XYZ" },
        .{ rs, "[a-q][^u-z]{13}x" },
        .{ rs, "\\w+\\s+Holmes" },
        .{ rs, "\\w+\\d*\\s+Holmes" },
        .{ rs, "(?:\\w+|[.-]+)+\\s+Holmes" },
        .{ rs, "\\b\\w+\\s+Holmes" },
        .{ rs, "\\w+\\sHolmes" },
        .{ rs, "[a-z]+[0-9]+Holmes" },
        .{ rs, "(\\w+)(\\s+)Holmes" },
        .{ rs, "(?-u:[A-Za-z]+[0-9]+Holmes)" },
        .{ rs, "[A-Z][0-9]XYZ" },
        .{ rs, "[a-z]shing" },
        .{ rs, "[a-q][^u-z]{23}x" },
        .{ rs, "\\w+ jumps" },
        .{ rs, "(\\w+)@(\\w+)\\.com" },
        .{ co, "\\b\\w+nn\\b" },
        .{ co, "\\w+\\w+Holmes" },
        .{ co, "\\w+\\s*Holmes" },
        .{ co, "[a-z]+[0-9a]+xyz" },
        .{ co, "[a-z]+[0-9]+a1" },
        .{ co, "(?:.abc)?[a]+[b]+c" },
        .{ co, "^\\d+XYZ" },
        .{ co, "(?:[A-Za-z]ab)?b" },
        .{ co, "abc\\w+XYZ" },
        .{ co, "[a-z]+" },
        .{ co, ".abb|b" },
        .{ co, ".bb|b" },
        .{ co, "a-ing-ing|ing" },
        .{ co, "(?:[a-wyz]{3}|[a-wyz]).b" },
        .{ co, "(?:[ac-z]{2}b[ac-z])?[ac-z]b" },
        .{ co, "(?:[a-z]cb|c)[a-z]*b" },
        // `[a-z]+` can contain `ing` and there is no separator, so the
        // proof fails (Rust picks core too; it benchmarks `[a-z]shing`).
        .{ co, "[a-z]+ing" },

        .{ ri, "(a|aa)b" },
        .{ ri, "\\w+@\\w+" },
        .{ ri, "(?P<email>[.\\pL]+@(?P<domain>[.\\pL]+))" },
        .{ ri, "[A-Z][0-9]@(foo|bar)" },
        .{ ri, "\\w+\\s+Holmes\\s+\\w+" },
        .{ ri, "\\w+\\d*\\s+Holmes\\s+\\w+" },
        .{ ri, "\\b\\w+\\s+Holmes\\s+\\w+" },
        .{ ri, "\\w+\\s+(?:Holmes|Watson)\\s+\\w+" },
        .{ ri, "\\s[A-Za-z]{0,12}ing\\s" },
        .{ ri, "\\s[A-Za-z]*ing\\s" },
        .{ ri, "\\b\\s[A-Za-z]{0,12}ing\\s" },
        .{ ri, "(\\s)([A-Za-z]{0,12})ing\\s" },
        .{ co, "\\s[\\sA-Za-z]{0,12}ing\\s" },
        .{ co, "\\s*[A-Za-z]{0,12}ing\\s" },
        .{ co, "^\\w+@\\w+" },
        .{ co, "abc\\w+@\\w+" },
        .{ co, "\\w+" },
        .{ co, "a.*@\\w+" },
        .{ co, "(?:[ac-z]{3}|[ac-z])(?:aba|baa)" },
        .{ co, "(?:.abc)?[a]+[b]+c.*" },
        .{ co, "Sherlock" }, // a pure literal: no strategy needed
    };
    for (cases) |c| try expectStrategy(c[0], &.{c[1]}, .{});

    try expectStrategy(ra, &.{ "\\w+Holmes$", "\\w+Watson$" }, .{});
    try expectStrategy(co, &.{ "\\d+XYZ", "\\w+XYZ" }, .{});
    try expectStrategy(co, &.{ "\\d+XYZ", "\\w+ABC" }, .{});
    try expectStrategy(co, &.{ "\\d+b", ".bb|b" }, .{});
    try expectStrategy(co, &.{ "\\d+b", "ab" }, .{});
    try expectStrategy(co, &.{ "\\w+@\\w+", "\\w+#\\w+" }, .{});

    // Switches.
    try expectStrategy(co, &.{"\\w+Holmes$"}, .{ .use_reverse_anchored = false });
    try expectStrategy(co, &.{"\\w+Holmes$"}, .{ .use_lazy = false });
    try expectStrategy(ri, &.{"\\d+XYZ"}, .{ .use_reverse_suffix = false });
    try expectStrategy(co, &.{"\\d+XYZ"}, .{ .use_prefilter = false });
    try expectStrategy(co, &.{"\\d+XYZ"}, .{ .match_kind = .all });
    try expectStrategy(co, &.{"\\d+XYZ"}, .{ .use_lazy = false });
    try expectStrategy(co, &.{"\\w+@\\w+"}, .{ .use_reverse_inner = false });
    try expectStrategy(co, &.{"\\w+@\\w+"}, .{ .use_prefilter = false });
    try expectStrategy(co, &.{"\\w+@\\w+"}, .{ .match_kind = .all });
    // Turning reverse suffix off lets reverse inner try (Holmes is inner
    // to the top-level concatenation).
    try expectStrategy(ri, &.{"\\w+\\s+Holmes"}, .{ .use_reverse_suffix = false });

    // A pure literal skips the strategies entirely.
    const lit = try testMeta(testing.allocator, "Sherlock", .{});
    defer lit.destroy();
    try testing.expect(lit.pure_literal);
}

/// Search `pattern` with the default config and with the PikeVM alone;
/// both must give `want`. Returns the strategy that answered.
fn expectSearch(pattern: []const u8, hay: []const u8, span: core.Span, want: ?core.Span) !StrategyKind {
    const gpa = testing.allocator;
    const m = try testMeta(gpa, pattern, .{});
    defer m.destroy();
    const slow = try testMeta(gpa, pattern, .{ .use_lazy = false, .use_onepass = false, .use_backtrack = false, .use_prefilter = false });
    defer slow.destroy();
    var c = try m.createCache(gpa);
    defer c.deinit();
    var sc = try slow.createCache(gpa);
    defer sc.deinit();
    const in = Input.init(hay).withSpan(span);
    const want_m: ?Match = if (want) |w| .{ .pattern = 0, .span = w } else null;
    try testing.expectEqual(want_m, slow.search(&sc, in));
    try testing.expectEqual(want != null, m.isMatch(&c, in));
    const got = m.search(&c, in);
    testing.expectEqual(want_m, got) catch |e| {
        std.debug.print("pattern {s} on {s}: got {any}\n", .{ pattern, hay, got });
        return e;
    };
    return c.last_strategy;
}

test "reverse strategies: known tricky cases" {
    const all = struct {
        fn of(hay: []const u8) core.Span {
            return .{ .start = 0, .end = hay.len };
        }
    }.of;
    // rust-lang/regex#1354: the first candidate confirms a later match.
    _ = try expectSearch("a-ing-ing|ing", "a-ing-ing", all("a-ing-ing"), .{ .start = 0, .end = 9 });
    _ = try expectSearch(".abb|b", "zzzabbz", all("zzzabbz"), .{ .start = 2, .end = 6 });
    _ = try expectSearch(".bb|b", "zabb", all("zabb"), .{ .start = 1, .end = 4 });
    _ = try expectSearch("(?:[a-wyz]{3}|[a-wyz]).b", "xaaabb", all("xaaabb"), .{ .start = 1, .end = 6 });
    _ = try expectSearch("(?:[ac-z]{2}b[ac-z])?[ac-z]b", "!aabaab", all("!aabaab"), .{ .start = 1, .end = 7 });
    _ = try expectSearch("(?:[a-z]cb|c)[a-z]*b", "!acbzb", all("!acbzb"), .{ .start = 1, .end = 6 });
    _ = try expectSearch("(?:.abc)?a+b+c", "xabcabc", all("xabcabc"), .{ .start = 0, .end = 7 });
    _ = try expectSearch("(?:..acbb|b)a(?:c|d)", "xzbacbbac", all("xzbacbbac"), .{ .start = 1, .end = 9 });
    // The suffix match is not the end of the leftmost-first match.
    _ = try expectSearch("[a-z]+ing", "tingling", all("tingling"), .{ .start = 0, .end = 8 });

    // Reverse suffix: an earlier occurrence inside the prefix is rejected.
    // The reverse scan from the second candidate must read one byte past
    // the first candidate's end to see the dead state, so it stops and the
    // core answers (Rust does the same; checked with its trace log).
    try testing.expectEqual(StrategyKind.core, try expectSearch("\\w+\\s+Holmes", "abcHolmes xyz Holmes", all("abcHolmes xyz Holmes"), .{ .start = 10, .end = 20 }));
    try testing.expectEqual(StrategyKind.reverse_suffix, try expectSearch("\\w+\\s+Holmes", "abcHolmes, xyz Holmes", all("abcHolmes, xyz Holmes"), .{ .start = 11, .end = 21 }));
    try testing.expectEqual(StrategyKind.reverse_suffix, try expectSearch("\\w+\\s+Holmes", "no match Holmes", .{ .start = 8, .end = 15 }, null));
    try testing.expectEqual(StrategyKind.reverse_suffix, try expectSearch("[A-Z][0-9]XYZ", "a1XYZ, B2XYZ", all("a1XYZ, B2XYZ"), .{ .start = 7, .end = 12 }));
    // `\w+foobar\b`: suffix found, reverse scan succeeds, yet the `\b`
    // fails, so there is no match (Rust's reverse-suffix-300).
    _ = try expectSearch("\\w+foobar\\b", "xyzfoobarZ", all("xyzfoobarZ"), null);

    // Reverse inner.
    try testing.expectEqual(StrategyKind.reverse_inner, try expectSearch("\\w+\\s+Holmes\\s+\\w+", "said Sherlock  Holmes quietly", all("said Sherlock  Holmes quietly"), .{ .start = 5, .end = 29 }));
    try testing.expectEqual(StrategyKind.reverse_inner, try expectSearch("\\w+\\s+Holmes\\s+\\w+", "x Holmes !", all("x Holmes !"), null));
    try testing.expectEqual(StrategyKind.reverse_inner, try expectSearch("\\w+@\\w+", "mail: bob@example.com", all("mail: bob@example.com"), .{ .start = 6, .end = 17 }));
    _ = try expectSearch("(?:(\\d+)[:.])?(\\d{1,2})[:.](\\d{2})", "102:12:39", all("102:12:39"), .{ .start = 0, .end = 9 });
    _ = try expectSearch("(?:([0-9][0-9][0-9]):)?([0-9][0-9]):([0-9][0-9])", "102:12:39", all("102:12:39"), .{ .start = 0, .end = 9 });

    // Reverse anchored.
    try testing.expectEqual(StrategyKind.reverse_anchored, try expectSearch("\\d+$", "abc 123", all("abc 123"), .{ .start = 4, .end = 7 }));
    try testing.expectEqual(StrategyKind.reverse_anchored, try expectSearch("\\d+$", "abc 123", .{ .start = 0, .end = 6 }, null));
    try testing.expectEqual(StrategyKind.reverse_anchored, try expectSearch("\\d+$", "123", .{ .start = 1, .end = 3 }, .{ .start = 1, .end = 3 }));
    try testing.expectEqual(StrategyKind.reverse_anchored, try expectSearch("a*$", "baa", all("baa"), .{ .start = 1, .end = 3 }));
}

test "reverse strategies: captures and anchored searches" {
    const gpa = testing.allocator;
    const cases = [_]struct { []const u8, StrategyKind }{
        .{ "(\\w+)\\s+(Holmes)", .reverse_suffix },
        .{ "(\\w+)\\s+(Holmes)\\s+(\\w+)", .reverse_inner },
        .{ "(\\w+) (\\w+)$", .reverse_anchored },
    };
    const hay = "said Sherlock Holmes again";
    for (cases) |c| {
        const m = try testMeta(gpa, c[0], .{});
        defer m.destroy();
        try testing.expectEqual(c[1], m.strategyKind());
        const slow = try testMeta(gpa, c[0], .{ .use_lazy = false, .use_onepass = false, .use_backtrack = false });
        defer slow.destroy();
        var cache = try m.createCache(gpa);
        defer cache.deinit();
        var sc = try slow.createCache(gpa);
        defer sc.deinit();
        for ([_]core.Anchored{ .no, .yes }) |anch| {
            for (0..hay.len + 1) |start| {
                const in = Input.init(hay).withSpan(.{ .start = start, .end = hay.len }).withAnchored(anch);
                var got: [8]Slot = @splat(null);
                var want: [8]Slot = @splat(null);
                const n = m.groupInfo().slot_len;
                try testing.expectEqual(slow.searchSlots(&sc, in, want[0..n]), m.searchSlots(&cache, in, got[0..n]));
                try testing.expectEqualSlices(Slot, want[0..n], got[0..n]);
                if (anch == .no and start == 0) try testing.expectEqual(c[1], cache.last_strategy);
                if (anch == .yes) try testing.expectEqual(StrategyKind.core, cache.last_strategy);
            }
        }
    }
}

test "reverse strategies fall back on quadratic inputs" {
    const gpa = testing.allocator;
    // Every "xyz" is a candidate and the reverse scan of `[a-z]*` runs back
    // to the start of the haystack each time: quadratic without the guard.
    const n = 200_000;
    const hay = try gpa.alloc(u8, 3 * n + 8);
    defer gpa.free(hay);
    for (0..n) |i| @memcpy(hay[3 * i ..][0..3], "xyz");
    const tail = " abxyz1!";
    @memcpy(hay[3 * n ..], tail);
    const body = hay[0 .. 3 * n];

    {
        const m = try testMeta(gpa, "\\s[a-z]*xyz", .{});
        defer m.destroy();
        try testing.expectEqual(StrategyKind.reverse_suffix, m.strategyKind());
        var c = try m.createCache(gpa);
        defer c.deinit();
        try testing.expectEqual(@as(?Match, null), m.search(&c, Input.init(body)));
        try testing.expectEqual(StrategyKind.core, c.last_strategy);
        try testing.expectEqual(@as(usize, 1), c.quadratic_retries);
        try testing.expect(!m.isMatch(&c, Input.init(body)));
        try testing.expectEqual(@as(usize, 2), c.quadratic_retries);
        const found = m.search(&c, Input.init(hay)).?;
        try testing.expectEqual(core.Span{ .start = 3 * n, .end = 3 * n + 6 }, found.span);
        // No re-scanning here: the strategy answers.
        try testing.expectEqual(core.Span{ .start = 3 * n, .end = 3 * n + 6 }, m.search(&c, Input.init(hay).withSpan(.{ .start = 3 * n - 2, .end = hay.len })).?.span);
        try testing.expectEqual(StrategyKind.reverse_suffix, c.last_strategy);
    }
    {
        // Reverse inner, reverse scan: same shape.
        const m = try testMeta(gpa, "\\s[a-z]*xyz[a-z]*\\d", .{});
        defer m.destroy();
        try testing.expectEqual(StrategyKind.reverse_inner, m.strategyKind());
        var c = try m.createCache(gpa);
        defer c.deinit();
        try testing.expectEqual(@as(?Match, null), m.search(&c, Input.init(body)));
        try testing.expectEqual(@as(usize, 1), c.quadratic_retries);
        try testing.expectEqual(core.Span{ .start = 3 * n, .end = 3 * n + 7 }, m.search(&c, Input.init(hay)).?.span);
        try testing.expectEqual(@as(usize, 2), c.quadratic_retries);
        try testing.expectEqual(core.Span{ .start = 3 * n, .end = 3 * n + 7 }, m.search(&c, Input.init(hay).withSpan(.{ .start = 3 * n - 2, .end = hay.len })).?.span);
        try testing.expectEqual(StrategyKind.reverse_inner, c.last_strategy);
        try testing.expectEqual(@as(usize, 2), c.quadratic_retries);
        // Reverse inner, forward scan: the first candidate confirms a start
        // but the forward scan runs to the end without a match; the next
        // candidate starts before that.
        hay[0] = ' ';
        try testing.expectEqual(@as(?Match, null), m.search(&c, Input.init(body)));
        try testing.expectEqual(@as(usize, 3), c.quadratic_retries);
        try testing.expectEqual(StrategyKind.core, c.last_strategy);
    }
}

test "reverse strategies fall back when the lazy DFA quits" {
    const gpa = testing.allocator;
    // A Unicode `\b` makes the DFA quit on non-ASCII bytes.
    const m = try testMeta(gpa, "\\b\\w+\\s+Holmes", .{});
    defer m.destroy();
    try testing.expectEqual(StrategyKind.reverse_suffix, m.strategyKind());
    var c = try m.createCache(gpa);
    defer c.deinit();
    const hay = "\u{e9}Sherlock Holmes";
    try testing.expectEqual(core.Span{ .start = 0, .end = hay.len }, m.search(&c, Input.init(hay)).?.span);
    try testing.expectEqual(StrategyKind.core, c.last_strategy);
    try testing.expect(c.last_engine != .lazy and c.last_engine != .reverse_suffix);
    try testing.expect(m.isMatch(&c, Input.init(hay)));
    // ASCII only: the strategy answers.
    try testing.expectEqual(core.Span{ .start = 0, .end = 15 }, m.search(&c, Input.init("Sherlock Holmes")).?.span);
    try testing.expectEqual(EngineKind.reverse_suffix, c.last_engine);
}

test "meta clears slots when there is no match" {
    // Found by fuzzing: the PikeVM rejects an empty match inside a UTF-8
    // sequence but used to leave its positions in the slots.
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const hir = try syntax.parse(arena.allocator(), "|bcb(b)|bcb(b)(c|bcd)(d*)", .{}, null);
    for ([_]bool{ true, false }) |fast| {
        const m = try Meta.create(gpa, &.{hir}, .{ .use_lazy = fast, .use_onepass = fast, .use_backtrack = fast, .use_prefilter = fast });
        defer m.destroy();
        var cache = try m.createCache(gpa);
        defer cache.deinit();
        var slots: [10]?usize = @splat(7);
        var in = Input.init("\xab\x7f");
        in.anchored = .yes;
        try std.testing.expectEqual(@as(?PatternID, null), m.searchSlots(&cache, in, &slots));
        for (slots) |sl| try std.testing.expectEqual(@as(?usize, null), sl);
    }
}
