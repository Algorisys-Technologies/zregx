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
//! Every engine gives the same answers (the test suite checks this), so
//! the choice only affects speed.
//!
//! Follows `regex-automata::meta::strategy::Core` (MIT/Apache-2.0).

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

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const Input = core.Input;
const Match = core.Match;
const PatternID = core.PatternID;
const Slot = ?usize;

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
};

pub const BuildError = nfa_mod.Error;

/// Which engine answered a search. For tests and diagnostics.
pub const EngineKind = enum { pikevm, backtrack, onepass, lazy, literal };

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
        return self;
    }

    pub fn destroy(self: *Meta) void {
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

    pub fn groupInfo(self: *const Meta) *const nfa_mod.GroupInfo {
        return &self.nfa.group_info;
    }

    pub fn createCache(self: *const Meta, gpa: Allocator) Allocator.Error!Cache {
        var c: Cache = .{ .gpa = gpa, .pikevm = try self.pikevm.createCache(gpa) };
        errdefer c.deinit();
        if (self.backtrack) |*bt| c.backtrack = try bt.createCache(gpa);
        if (self.onepass) |*op| c.onepass = try op.createCache(gpa);
        if (self.lazy) |*lz| c.lazy = try lz.createCache(gpa);
        c.slots = try gpa.alloc(Slot, self.nfa.group_info.implicitSlotLen());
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
        if (self.lazy) |*lz| {
            if (lz.search(&cache.lazy.?, input, self.prefilterPtr())) |m| {
                cache.last_engine = .lazy;
                return m;
            } else |_| {}
        }
        return self.searchNofail(cache, input);
    }

    pub fn isMatch(self: *const Meta, cache: *Cache, input: Input) bool {
        const in = input.withEarliest(true);
        if (self.pure_literal) return self.searchLiteral(cache, in) != null;
        if (self.lazy) |*lz| {
            if (lz.isMatch(&cache.lazy.?, in, self.prefilterPtr())) |yes| {
                cache.last_engine = .lazy;
                return yes;
            } else |_| {}
        }
        return self.searchSlotsNofail(cache, in, &.{}) != null;
    }

    /// Fill `slots` (implicit-first layout; any length) for the leftmost
    /// match and return its pattern.
    pub fn searchSlots(self: *const Meta, cache: *Cache, input: Input, slots: []Slot) ?PatternID {
        if (slots.len <= self.nfa.group_info.implicitSlotLen()) {
            const m = self.search(cache, input) orelse return null;
            const i = 2 * @as(usize, m.pattern);
            if (i < slots.len) slots[i] = m.span.start;
            if (i + 1 < slots.len) slots[i + 1] = m.span.end;
            return m.pattern;
        }
        if (self.onepassFor(input) != null) return self.searchSlotsNofail(cache, input, slots);
        const lz = if (self.lazy) |*lz| lz else return self.searchSlotsNofail(cache, input, slots);
        const m = (lz.search(&cache.lazy.?, input, self.prefilterPtr()) catch return self.searchSlotsNofail(cache, input, slots)) orelse return null;
        // Groups: search only the match, anchored to its pattern.
        const narrowed = input.withSpan(m.span).withAnchored(.{ .pattern = m.pattern });
        return self.searchSlotsNofail(cache, narrowed, slots);
    }

    /// Which patterns match anywhere in `input`.
    pub fn whichOverlappingMatches(self: *const Meta, cache: *Cache, input: Input, set: *core.PatternSet) void {
        if (self.pure_literal) {
            if (self.searchLiteral(cache, input) != null) set.insert(0);
            return;
        }
        cache.last_engine = .pikevm;
        self.pikevm.whichOverlappingMatches(&cache.pikevm, input, set);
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
    /// The engine that answered the last search.
    last_engine: EngineKind = .pikevm,

    pub fn deinit(self: *Cache) void {
        self.pikevm.deinit();
        if (self.backtrack) |*c| c.deinit();
        if (self.onepass) |*c| c.deinit();
        if (self.lazy) |*c| c.deinit();
        self.gpa.free(self.slots);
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
    const m = try testMeta(gpa, "(\\w+)@(\\w+)\\.com", .{});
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
