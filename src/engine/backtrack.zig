//! Bounded backtracker: a depth-first NFA search with a visited set.
//!
//! Port of `regex-automata::nfa::thompson::backtrack` (MIT/Apache-2.0).
//!
//! Classic backtracking explores one thread at a time and can take
//! exponential time. This engine remembers every (NFA state, haystack
//! position) pair it has already explored in a bitset and never explores a
//! pair twice, so a search is O(m · n). The price is memory: the bitset
//! needs `states × (span length + 1)` bits. The bitset has a fixed budget
//! (`Config.visited_capacity`), so the engine only works for haystacks up to
//! `maxHaystackLen()`. Longer inputs return `error.HaystackTooLong` and the
//! caller falls back to another engine (the PikeVM).
//!
//! Within that budget it is usually faster than the PikeVM, because it
//! follows one thread and writes capture slots in place instead of copying
//! them between threads.
//!
//! Semantics follow Rust's backtracker:
//! - Leftmost-first only. `MatchKind.all` has no meaning for a search that
//!   stops at the first match it finds, so there is no match-kind setting.
//! - `Input.earliest` is ignored. The backtracker already stops as soon as
//!   it knows a match; that match is the leftmost-first match, which is a
//!   valid answer for "is there a match" but its end is not the earliest
//!   possible end that the PikeVM reports with `earliest`.

const std = @import("std");
const core = @import("../core.zig");
const nfa_mod = @import("../nfa/nfa.zig");
const empty = @import("../util/empty.zig");

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const StateID = core.StateID;
const PatternID = core.PatternID;
const Input = core.Input;
const HalfMatch = core.HalfMatch;

/// A capture slot: a haystack offset, or null if the group did not take part.
pub const Slot = ?usize;

/// Options for the bounded backtracker.
pub const Config = struct {
    /// Heap memory, in bytes, for the visited bitset. Rust's default is
    /// 256 KiB. A bigger value raises `maxHaystackLen()`.
    visited_capacity: usize = 256 * (1 << 10),
};

/// The errors a backtracker search can return.
pub const Error = error{
    /// The search span needs more visited bits than `visited_capacity`
    /// allows. Use another engine.
    HaystackTooLong,
    OutOfMemory,
};

/// The smallest `Config.visited_capacity` (in bytes) that lets `nfa`
/// search `input`. This grows with NFA size × span length.
pub fn minVisitedCapacity(nfa: *const NFA, input: Input) usize {
    return divCeil(nfa.states.len * (input.span.len() + 1), 8);
}

/// A bounded backtracker over an NFA. It is read-only and safe to share between
/// threads; each thread needs its own `Cache`.
pub const BoundedBacktracker = struct {
    nfa: *const NFA,
    config: Config = .{},

    /// Makes a new, empty cache. It grows on the first search. The caller must
    /// call `deinit`.
    pub fn createCache(self: *const BoundedBacktracker, gpa: Allocator) Allocator.Error!Cache {
        _ = self;
        return Cache.init(gpa);
    }

    /// The longest search span (in bytes) this backtracker accepts. Can be
    /// 0 for a large NFA with a small visited capacity.
    pub fn maxHaystackLen(self: *const BoundedBacktracker) usize {
        // Capacity is given in bytes but used as bits.
        const capacity = std.math.mul(usize, 8, self.config.visited_capacity) catch std.math.maxInt(usize);
        const blocks = divCeil(capacity, Visited.block_size);
        const real_capacity = std.math.mul(usize, blocks, Visited.block_size) catch std.math.maxInt(usize);
        return (real_capacity / self.nfa.states.len) -| 1;
    }

    /// Run a search and fill `slots` (any length; extra slots stay null,
    /// missing ones are not reported). Returns the matching pattern.
    /// Fails with `error.HaystackTooLong` if the span is longer than
    /// `maxHaystackLen()`.
    pub fn searchSlots(self: *const BoundedBacktracker, cache: *Cache, input: Input, slots: []Slot) Error!?PatternID {
        const utf8empty = self.nfa.has_empty and self.nfa.utf8;
        if (!utf8empty) return if (try self.searchSlotsImp(cache, input, slots)) |hm| hm.pattern else null;
        // Empty-match handling needs the match end, which lives in the
        // implicit slots.
        const min = self.nfa.group_info.implicitSlotLen();
        if (slots.len >= min) return if (try self.searchSlotsImp(cache, input, slots)) |hm| hm.pattern else null;
        var enough_buf: [64]Slot = undefined;
        const enough = if (min <= enough_buf.len) enough_buf[0..min] else try cache.gpa.alloc(Slot, min);
        defer if (min > enough_buf.len) cache.gpa.free(enough);
        const got = try self.searchSlotsImp(cache, input, enough);
        @memcpy(slots, enough[0..slots.len]);
        return if (got) |hm| hm.pattern else null;
    }

    /// Like `searchSlots` but only answers whether a match exists.
    pub fn isMatch(self: *const BoundedBacktracker, cache: *Cache, input: Input) Error!bool {
        return (try self.searchSlots(cache, input.withEarliest(true), &.{})) != null;
    }

    fn searchSlotsImp(self: *const BoundedBacktracker, cache: *Cache, input: Input, slots: []Slot) Error!?HalfMatch {
        const hm = (try self.searchImp(cache, input, slots)) orelse return null;
        const utf8empty = self.nfa.has_empty and self.nfa.utf8;
        if (!utf8empty) return hm;
        var err: ?Error = null;
        const got = empty.skipSplitsFwd(input, hm, hm.offset, Ctx{ .bt = self, .cache = cache, .slots = slots, .err = &err }, Ctx.find);
        if (err) |e| return e;
        return got;
    }

    const Ctx = struct {
        bt: *const BoundedBacktracker,
        cache: *Cache,
        slots: []Slot,
        err: *?Error,
        fn find(ctx: Ctx, in: Input) ?empty.Found(HalfMatch) {
            const hm = (ctx.bt.searchImp(ctx.cache, in, ctx.slots) catch |e| {
                ctx.err.* = e;
                return null;
            }) orelse return null;
            return .{ .value = hm, .offset = hm.offset };
        }
    };

    /// Standard leftmost backtracking. Capture spans are written straight
    /// into `slots`, so they are cleared first.
    fn searchImp(self: *const BoundedBacktracker, cache: *Cache, input: Input, slots: []Slot) Error!?HalfMatch {
        @memset(slots, null);
        try cache.setupSearch(self, input);
        if (input.isDone()) return null;
        // An unanchored search still starts from the anchored start state:
        // the loop below tries each start position in turn.
        var anchored: bool = undefined;
        var start_id: StateID = undefined;
        switch (input.anchored) {
            .no => {
                anchored = self.nfa.always_anchored;
                start_id = self.nfa.start_anchored;
            },
            .yes => {
                anchored = true;
                start_id = self.nfa.start_anchored;
            },
            .pattern => |pid| {
                if (pid >= self.nfa.patternLen()) return null;
                anchored = true;
                start_id = self.nfa.start_pattern[pid];
            },
        }
        if (anchored) return self.backtrack(cache, input, input.start(), start_id, slots);
        var at = input.start();
        while (at <= input.end()) : (at += 1) {
            if (try self.backtrack(cache, input, at, start_id, slots)) |hm| return hm;
        }
        return null;
    }

    /// Look for a match that starts at `at`.
    fn backtrack(self: *const BoundedBacktracker, cache: *Cache, input: Input, at: usize, start_id: StateID, slots: []Slot) Error!?HalfMatch {
        try cache.stack.append(cache.gpa, .{ .step = .{ .sid = start_id, .at = at } });
        while (cache.stack.pop()) |frame| {
            switch (frame) {
                .step => |s| if (try self.step(cache, input, s.sid, s.at, slots)) |hm| return hm,
                .restore => |r| slots[r.slot] = r.offset,
            }
        }
        return null;
    }

    /// Follow one thread until it matches or dies. Alternatives it skips
    /// are pushed on the stack and tried later by `backtrack`.
    fn step(self: *const BoundedBacktracker, cache: *Cache, input: Input, sid_in: StateID, at_in: usize, slots: []Slot) Error!?HalfMatch {
        var sid = sid_in;
        var at = at_in;
        const hay = input.haystack;
        while (true) {
            if (!cache.visited.insert(sid, at - input.start())) return null;
            switch (self.nfa.states[sid]) {
                .byte_range => |t| {
                    // The thread may run ahead of the caller's span, so
                    // check the span end, not just the haystack end.
                    if (at >= input.end() or !t.matches(hay[at])) return null;
                    sid = t.next;
                    at += 1;
                },
                .sparse => |st| {
                    if (at >= input.end()) return null;
                    sid = (nfa_mod.State{ .sparse = st }).nextOnByte(hay[at]) orelse return null;
                    at += 1;
                },
                .look => |l| {
                    if (!self.nfa.look_matcher.matches(l.look, hay, at)) return null;
                    sid = l.next;
                },
                .@"union" => |alts| {
                    if (alts.len == 0) return null;
                    sid = alts[0];
                    var j = alts.len;
                    while (j > 1) {
                        j -= 1;
                        try cache.stack.append(cache.gpa, .{ .step = .{ .sid = alts[j], .at = at } });
                    }
                },
                .binary_union => |b| {
                    sid = b.alt1;
                    try cache.stack.append(cache.gpa, .{ .step = .{ .sid = b.alt2, .at = at } });
                },
                .capture => |cp| {
                    if (cp.slot < slots.len) {
                        try cache.stack.append(cache.gpa, .{ .restore = .{ .slot = cp.slot, .offset = slots[cp.slot] } });
                        slots[cp.slot] = at;
                    }
                    sid = cp.next;
                },
                .fail => return null,
                .match => |pid| return .{ .pattern = pid, .offset = at },
            }
        }
    }
};

/// A stack frame. The explicit stack replaces recursion.
const Frame = union(enum) {
    /// Explore from `sid` at haystack position `at`.
    step: struct { sid: StateID, at: usize },
    /// Undo a capture write when backtracking out of its branch, so a
    /// group only reports a span if the match went through it.
    restore: struct { slot: u32, offset: Slot },
};

/// Which (state, offset) pairs this search has explored. States are rows;
/// offsets (relative to the span start, 0..=len) are columns.
const Visited = struct {
    const Block = usize;
    const block_size = @bitSizeOf(Block);

    bitset: std.ArrayList(Block) = .empty,
    stride: usize = 0,

    fn insert(self: *Visited, sid: StateID, at: usize) bool {
        const i = @as(usize, sid) * self.stride + at;
        const block = &self.bitset.items[i / block_size];
        const bit = @as(Block, 1) << @intCast(i % block_size);
        if (block.* & bit != 0) return false;
        block.* |= bit;
        return true;
    }

    fn setupSearch(self: *Visited, gpa: Allocator, bt: *const BoundedBacktracker, input: Input) Error!void {
        // Matches are delayed to include the span end itself (for `$`), so
        // each row has len + 1 columns.
        const haylen = if (input.isDone()) 0 else input.span.len();
        self.stride = haylen + 1;
        const needed = std.math.mul(usize, bt.nfa.states.len, self.stride) catch return error.HaystackTooLong;
        const max = std.math.mul(usize, 8, bt.config.visited_capacity) catch std.math.maxInt(usize);
        if (needed > max) return error.HaystackTooLong;
        const blocks = divCeil(needed, block_size);
        try self.bitset.resize(gpa, blocks);
        @memset(self.bitset.items, 0);
    }
};

/// Mutable scratch for one search at a time. Not shared between threads.
pub const Cache = struct {
    gpa: Allocator,
    stack: std.ArrayList(Frame) = .empty,
    visited: Visited = .{},

    /// Makes an empty cache. It does not allocate until the first search.
    pub fn init(gpa: Allocator) Allocator.Error!Cache {
        return .{ .gpa = gpa };
    }

    /// Frees the memory of the cache.
    pub fn deinit(self: *Cache) void {
        self.stack.deinit(self.gpa);
        self.visited.bitset.deinit(self.gpa);
    }

    /// Heap bytes held by this cache.
    pub fn memoryUsage(self: *const Cache) usize {
        return self.stack.capacity * @sizeOf(Frame) + self.visited.bitset.capacity * @sizeOf(Visited.Block);
    }

    fn setupSearch(self: *Cache, bt: *const BoundedBacktracker, input: Input) Error!void {
        self.stack.clearRetainingCapacity();
        try self.visited.setupSearch(self.gpa, bt, input);
    }
};

fn divCeil(a: usize, b: usize) usize {
    return a / b + @intFromBool(a % b != 0);
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;
const syntax = @import("../syntax/syntax.zig");
const PikeVM = @import("pikevm.zig").PikeVM;

fn compileMany(patterns: []const []const u8, config: nfa_mod.Config) !NFA {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const hirs = try arena.allocator().alloc(syntax.Hir, patterns.len);
    for (patterns, hirs) |p, *h| h.* = try syntax.parse(arena.allocator(), p, .{}, null);
    return nfa_mod.compile(testing.allocator, hirs, config);
}

fn expectSpans(bt: *const BoundedBacktracker, cache: *Cache, input: Input, want_pid: ?PatternID, want: []const Slot) !void {
    var slots: [16]Slot = undefined;
    const s = slots[0..bt.nfa.group_info.slot_len];
    const pid = try bt.searchSlots(cache, input, s);
    try testing.expectEqual(want_pid, pid);
    if (want_pid != null) try testing.expectEqualSlices(Slot, want, s);
}

test "backtrack: leftmost-first with captures" {
    var nfa = try compileMany(&.{"(a+)(b|bc)?"}, .{});
    defer nfa.deinit();
    const bt: BoundedBacktracker = .{ .nfa = &nfa };
    var cache = try bt.createCache(testing.allocator);
    defer cache.deinit();
    try expectSpans(&bt, &cache, Input.init("xxaabcz"), 0, &.{ 2, 5, 2, 4, 4, 5 });
    try expectSpans(&bt, &cache, Input.init("xxaaz"), 0, &.{ 2, 4, 2, 4, null, null });
    try expectSpans(&bt, &cache, Input.init("zzz"), null, &.{});
    // Anchored at a span start that does not match.
    try expectSpans(&bt, &cache, Input.init("xa").withAnchored(.yes), null, &.{});
}

test "backtrack: lazy and alternation priority" {
    var nfa = try compileMany(&.{"(a*?)(a|ab)"}, .{});
    defer nfa.deinit();
    const bt: BoundedBacktracker = .{ .nfa = &nfa };
    var cache = try bt.createCache(testing.allocator);
    defer cache.deinit();
    try expectSpans(&bt, &cache, Input.init("aab"), 0, &.{ 0, 1, 0, 0, 0, 1 });
}

test "backtrack: multiple patterns and anchored pattern" {
    var nfa = try compileMany(&.{ "b", "a" }, .{});
    defer nfa.deinit();
    const bt: BoundedBacktracker = .{ .nfa = &nfa };
    var cache = try bt.createCache(testing.allocator);
    defer cache.deinit();
    try expectSpans(&bt, &cache, Input.init("ab"), 1, &.{ null, null, 0, 1 });
    try expectSpans(&bt, &cache, Input.init("ab").withAnchored(.{ .pattern = 0 }), null, &.{});
    try expectSpans(&bt, &cache, Input.init("ab").withSpan(.{ .start = 1, .end = 2 }).withAnchored(.{ .pattern = 0 }), 0, &.{ 1, 2, null, null });
    try expectSpans(&bt, &cache, Input.init("ab").withAnchored(.{ .pattern = 7 }), null, &.{});
}

test "backtrack: utf8 empty matches do not split codepoints" {
    var nfa = try compileMany(&.{""}, .{});
    defer nfa.deinit();
    const bt: BoundedBacktracker = .{ .nfa = &nfa };
    var cache = try bt.createCache(testing.allocator);
    defer cache.deinit();
    // Start inside the snowman: the first empty match is at its end.
    const in = Input.init("☃").withSpan(.{ .start = 1, .end = 3 });
    try expectSpans(&bt, &cache, in, 0, &.{ 3, 3 });
    try testing.expectEqual(@as(?PatternID, null), try bt.searchSlots(&cache, in.withAnchored(.yes), &.{}));
    // Few slots still get the empty-match handling.
    try testing.expect(try bt.isMatch(&cache, in));
}

test "backtrack: haystack too long and capacity math" {
    var nfa = try compileMany(&.{"a+"}, .{});
    defer nfa.deinit();
    const bt: BoundedBacktracker = .{ .nfa = &nfa, .config = .{ .visited_capacity = 8 } };
    var cache = try bt.createCache(testing.allocator);
    defer cache.deinit();
    const max = bt.maxHaystackLen();
    const long = try testing.allocator.alloc(u8, max + 1);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    try testing.expectEqual(@as(?PatternID, 0), try bt.searchSlots(&cache, Input.init(long[0..max]), &.{}));
    try testing.expectError(error.HaystackTooLong, bt.searchSlots(&cache, Input.init(long), &.{}));
    // A sub-span within budget is fine even if the haystack is not.
    try testing.expect(try bt.isMatch(&cache, Input.init(long).withSpan(.{ .start = 1, .end = max + 1 })));
    try testing.expect(minVisitedCapacity(&nfa, Input.init(long)) > 8);

    // Rust regression: more states than visited bits gives 0, not a crash.
    var big = try compileMany(&.{"[0-9A-Za-z]{100}"}, .{});
    defer big.deinit();
    const bt2: BoundedBacktracker = .{ .nfa = &big, .config = .{ .visited_capacity = 10 } };
    try testing.expectEqual(@as(usize, 0), bt2.maxHaystackLen());
}

test "backtrack: no exponential blowup" {
    var nfa = try compileMany(&.{"(a*)*b"}, .{});
    defer nfa.deinit();
    const bt: BoundedBacktracker = .{ .nfa = &nfa };
    var cache = try bt.createCache(testing.allocator);
    defer cache.deinit();
    const hay: [200]u8 = @splat('a');
    try testing.expect(!try bt.isMatch(&cache, Input.init(&hay)));
}

test "backtrack: agrees with pikevm on look-around" {
    const pats = [_][]const u8{ "\\bfoo\\b", "(?m)^(\\w+)$", "\\B(o+)", "(?-u:\\b)x", "\\b{start}a" };
    const hay = "foo bar\nfoo\nxoo fooo ax";
    for (pats) |p| {
        var nfa = try compileMany(&.{p}, .{});
        defer nfa.deinit();
        const bt: BoundedBacktracker = .{ .nfa = &nfa };
        const vm: PikeVM = .{ .nfa = &nfa };
        var bc = try bt.createCache(testing.allocator);
        defer bc.deinit();
        var vc = try vm.createCache(testing.allocator);
        defer vc.deinit();
        var start: usize = 0;
        while (start <= hay.len) : (start += 1) {
            const in = Input.init(hay).withSpan(.{ .start = start, .end = hay.len });
            var s1: [8]Slot = @splat(null);
            var s2: [8]Slot = @splat(null);
            const p1 = try bt.searchSlots(&bc, in, &s1);
            const p2 = vm.searchSlots(&vc, in, &s2);
            try testing.expectEqual(p2, p1);
            try testing.expectEqualSlices(Slot, &s2, &s1);
        }
    }
}
