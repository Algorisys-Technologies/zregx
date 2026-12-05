//! The literal prefilter the regex engines call to skip to candidate
//! positions.
//!
//! Modelled on `regex-automata/src/util/prefilter/` from the Rust `regex`
//! project (MIT/Apache-2.0). A prefilter is built from a set of literals
//! extracted from a pattern. It reports where one of them occurs; the engine
//! then confirms (or rejects) a regex match from there.
//!
//! Choice of searcher, in order:
//! - 1, 2 or 3 single-byte literals: `memchr` / `memchr2` / `memchr3`;
//! - one literal: `memmem` (SIMD packed pair + Two-Way);
//! - up to 64 literals on a target with a SIMD byte shuffle: Teddy;
//! - otherwise: Aho-Corasick (leftmost-first).
//! No prefilter (null) when the set is empty or holds an empty literal,
//! since an empty literal matches at every position.
//!
//! Match semantics. `find` returns the leftmost-first literal occurrence:
//! earliest start, then lowest literal index. For `MatchKind.all` the
//! same answer is used, as Rust does: an engine only needs the earliest
//! start of a candidate, and that is the same under both kinds.

const std = @import("std");
const core = @import("../core.zig");
pub const memchr = @import("memchr.zig");
pub const memmem = @import("memmem.zig");
pub const teddy = @import("teddy.zig");
pub const aho_corasick = @import("aho_corasick.zig");

const Allocator = std.mem.Allocator;
const Span = core.Span;
const MatchKind = core.MatchKind;

/// A literal searcher that finds candidate match positions for a regex. It is
/// read-only and safe to share between threads.
pub const Prefilter = struct {
    /// Owned copies of the literals; `bytes` backs every slice.
    literals: []const []const u8,
    bytes: []u8,
    max_needle_len: usize,
    min_needle_len: usize,
    imp: Imp,

    /// The searcher that `init` picked for the literals.
    pub const Kind = enum { memchr, memchr2, memchr3, memmem, teddy, aho_corasick };

    const Imp = union(Kind) {
        memchr: u8,
        memchr2: [2]u8,
        memchr3: [3]u8,
        memmem: memmem.Finder,
        teddy: teddy.Teddy,
        aho_corasick: aho_corasick.AhoCorasick,
    };

    /// Builds a prefilter for `literals`, or returns null when none is
    /// useful (no literals, or an empty literal). The literals are copied.
    /// `kind` is accepted for symmetry with the engines; both kinds build the
    /// same leftmost-first searcher (see the file comment).
    pub fn init(gpa: Allocator, literals: []const []const u8, match_kind: MatchKind) !?Prefilter {
        _ = match_kind;
        if (literals.len == 0) return null;
        var total: usize = 0;
        var max_len: usize = 0;
        var min_len: usize = std.math.maxInt(usize);
        for (literals) |lit| {
            if (lit.len == 0) return null;
            total += lit.len;
            max_len = @max(max_len, lit.len);
            min_len = @min(min_len, lit.len);
        }
        const bytes = try gpa.alloc(u8, total);
        errdefer gpa.free(bytes);
        const lits = try gpa.alloc([]const u8, literals.len);
        errdefer gpa.free(lits);
        var off: usize = 0;
        for (literals, 0..) |lit, i| {
            @memcpy(bytes[off..][0..lit.len], lit);
            lits[i] = bytes[off..][0..lit.len];
            off += lit.len;
        }

        const imp: Imp = blk: {
            if (max_len == 1) switch (lits.len) {
                1 => break :blk .{ .memchr = lits[0][0] },
                2 => break :blk .{ .memchr2 = .{ lits[0][0], lits[1][0] } },
                3 => break :blk .{ .memchr3 = .{ lits[0][0], lits[1][0], lits[2][0] } },
                else => {},
            };
            if (lits.len == 1) break :blk .{ .memmem = memmem.Finder.init(lits[0]) };
            if (try teddy.Teddy.init(gpa, lits)) |t| break :blk .{ .teddy = t };
            break :blk .{ .aho_corasick = try aho_corasick.AhoCorasick.init(gpa, lits, .{ .kind = .leftmost_first }) };
        };
        return .{
            .literals = lits,
            .bytes = bytes,
            .max_needle_len = max_len,
            .min_needle_len = min_len,
            .imp = imp,
        };
    }

    /// Frees the literals and the searcher.
    pub fn deinit(self: *Prefilter, gpa: Allocator) void {
        switch (self.imp) {
            .teddy => |*t| t.deinit(gpa),
            .aho_corasick => |*a| a.deinit(gpa),
            else => {},
        }
        gpa.free(self.literals);
        gpa.free(self.bytes);
        self.* = undefined;
    }

    /// Which searcher was chosen.
    pub fn kind(self: *const Prefilter) Kind {
        return self.imp;
    }

    /// The span of the leftmost literal occurrence inside
    /// `haystack[span.start..span.end]` (absolute offsets), or null. The
    /// whole literal lies inside the span.
    pub fn find(self: *const Prefilter, haystack: []const u8, span: Span) ?Span {
        if (span.start > span.end or span.end > haystack.len) return null;
        const hay = haystack[span.start..span.end];
        const s = span.start;
        switch (self.imp) {
            .memchr => |b| {
                const i = memchr.memchr(b, hay) orelse return null;
                return .{ .start = s + i, .end = s + i + 1 };
            },
            .memchr2 => |b| {
                const i = memchr.memchr2(b[0], b[1], hay) orelse return null;
                return .{ .start = s + i, .end = s + i + 1 };
            },
            .memchr3 => |b| {
                const i = memchr.memchr3(b[0], b[1], b[2], hay) orelse return null;
                return .{ .start = s + i, .end = s + i + 1 };
            },
            .memmem => |*f| {
                const i = f.find(hay) orelse return null;
                return .{ .start = s + i, .end = s + i + f.needle.len };
            },
            .teddy => |*t| return (t.find(haystack, span) orelse return null).span,
            .aho_corasick => |*a| return (a.find(haystack, span) orelse return null).span,
        }
    }

    /// The span of a literal that occurs exactly at `span.start`, or null.
    /// With several candidates, the lowest literal index wins.
    pub fn prefix(self: *const Prefilter, haystack: []const u8, span: Span) ?Span {
        if (span.start > span.end or span.end > haystack.len) return null;
        const hay = haystack[span.start..span.end];
        const s = span.start;
        switch (self.imp) {
            .memchr => |b| return if (hay.len > 0 and hay[0] == b) .{ .start = s, .end = s + 1 } else null,
            .memchr2 => |b| return if (hay.len > 0 and (hay[0] == b[0] or hay[0] == b[1])) .{ .start = s, .end = s + 1 } else null,
            .memchr3 => |b| return if (hay.len > 0 and (hay[0] == b[0] or hay[0] == b[1] or hay[0] == b[2])) .{ .start = s, .end = s + 1 } else null,
            .memmem => |*f| return if (std.mem.startsWith(u8, hay, f.needle)) .{ .start = s, .end = s + f.needle.len } else null,
            .teddy => |*t| return (t.prefix(haystack, span) orelse return null).span,
            .aho_corasick => |*a| return (a.findAnchored(haystack, span) orelse return null).span,
        }
    }

    /// True when the searcher is expected to beat running an automaton over
    /// every byte. Same rules as Rust: the memchr family and memmem are fast;
    /// Teddy only when its shortest literal has 3+ bytes (shorter
    /// fingerprints give too many false candidates); Aho-Corasick never.
    pub fn isFast(self: *const Prefilter) bool {
        return switch (self.imp) {
            .memchr, .memchr2, .memchr3, .memmem => true,
            .teddy => self.min_needle_len >= 3,
            .aho_corasick => false,
        };
    }

    /// The length of the longest literal.
    pub fn maxNeedleLen(self: *const Prefilter) usize {
        return self.max_needle_len;
    }
};

/// Tracks whether a prefilter pays for itself during one search, and turns
/// it off ("inert") when it does not.
///
/// A prefilter call has a fixed cost. When candidates are close together
/// (a common literal such as `e` in English text) the engine spends more
/// time entering and leaving the prefilter than it would spend scanning
/// those bytes itself. The state counts calls and the bytes they skipped;
/// after `min_skips` calls, if the average skip is below
/// `min_avg_skip_bytes`, the prefilter is not used again for the rest of
/// the search. Port of the `PrefilterState` heuristic of the `memchr`
/// crate's `memmem` (and of older `aho-corasick` releases), MIT/Unlicense.
///
/// The state is mutable, so it lives in an engine's cache, never in the
/// compiled regex. A "search" is everything done on one haystack with
/// non-decreasing start positions, so an iterator over matches counts as
/// one search (as in `memchr`): `begin` resets the state when the haystack
/// changes or the start moves back.
pub const PrefilterState = struct {
    /// Prefilter calls so far in this search.
    skips: u32 = 0,
    /// Bytes those calls let the engine skip (saturating).
    skipped: u32 = 0,
    /// The prefilter was judged useless; do not call it again.
    inert: bool = false,
    hay_ptr: usize = 0,
    hay_len: usize = 0,
    last_start: usize = 0,

    /// Calls before the heuristic judges anything (memchr uses 50).
    pub const min_skips: u32 = 50;
    /// The average skip a prefilter must keep up (memchr uses 8).
    pub const min_avg_skip_bytes: u32 = 8;

    /// Called at the start of every engine search that may use the
    /// prefilter. Resets unless this continues the previous search. A
    /// repeat at the same start (`search` then `isMatch` on one input)
    /// continues it too: only a start that moves back begins a new scan.
    pub fn begin(self: *PrefilterState, haystack: []const u8, start: usize) void {
        const same = @intFromPtr(haystack.ptr) == self.hay_ptr and haystack.len == self.hay_len and start >= self.last_start;
        if (!same) self.* = .{ .hay_ptr = @intFromPtr(haystack.ptr), .hay_len = haystack.len };
        self.last_start = start;
    }

    /// Record one prefilter call that let the engine skip `bytes` bytes.
    pub fn update(self: *PrefilterState, bytes: usize) void {
        self.skips +|= 1;
        self.skipped +|= std.math.cast(u32, bytes) orelse std.math.maxInt(u32);
    }

    /// Whether the prefilter should still be called. Becomes false for good
    /// (until the next search) once the average skip is too small.
    pub fn isEffective(self: *PrefilterState) bool {
        if (self.inert) return false;
        if (self.skips < min_skips) return true;
        if (self.skipped >= min_avg_skip_bytes *| self.skips) return true;
        self.inert = true;
        return false;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "prefilter state turns inert when skips are short" {
    const hay_arr: [64]u8 = @splat('x');
    const hay: []const u8 = &hay_arr;
    var st: PrefilterState = .{};
    st.begin(hay, 1);
    // Long skips: stays effective.
    for (0..200) |_| {
        try testing.expect(st.isEffective());
        st.update(100);
    }
    try testing.expect(st.isEffective());
    // A start that moves back resets it; short skips make it inert after
    // min_skips.
    st.begin(hay, 0);
    var calls: usize = 0;
    while (st.isEffective()) : (calls += 1) st.update(1);
    try testing.expectEqual(@as(usize, PrefilterState.min_skips), calls);
    // Continuing the same search (start moves forward) keeps it inert...
    st.begin(hay, 10);
    try testing.expect(!st.isEffective());
    // ...and so does a repeat at the same start...
    st.begin(hay, 10);
    try testing.expect(!st.isEffective());
    // ...while a new haystack or a start that moves back resets it.
    st.begin(hay, 5);
    try testing.expect(st.isEffective());
    st.inert = true;
    st.begin(hay[1..], 20);
    try testing.expect(st.isEffective());
}

test {
    _ = memchr;
    _ = memmem;
    _ = teddy;
    _ = aho_corasick;
}

fn naiveFind(lits: []const []const u8, hay: []const u8, span: Span) ?Span {
    var pos = span.start;
    while (pos < span.end) : (pos += 1) {
        for (lits) |lit| {
            if (std.mem.startsWith(u8, hay[pos..span.end], lit)) return .{ .start = pos, .end = pos + lit.len };
        }
    }
    return null;
}

fn naivePrefix(lits: []const []const u8, hay: []const u8, span: Span) ?Span {
    for (lits) |lit| {
        if (std.mem.startsWith(u8, hay[span.start..span.end], lit)) return .{ .start = span.start, .end = span.start + lit.len };
    }
    return null;
}

test "prefilter chooses a searcher" {
    const gpa = testing.allocator;
    const Case = struct { lits: []const []const u8, kind: ?Prefilter.Kind };
    const big = blk: {
        var a: [100][]const u8 = undefined;
        for (&a) |*x| x.* = "zz";
        break :blk a;
    };
    const cases = [_]Case{
        .{ .lits = &.{}, .kind = null },
        .{ .lits = &.{ "a", "" }, .kind = null },
        .{ .lits = &.{"a"}, .kind = .memchr },
        .{ .lits = &.{ "a", "b" }, .kind = .memchr2 },
        .{ .lits = &.{ "a", "b", "c" }, .kind = .memchr3 },
        .{ .lits = &.{"foo"}, .kind = .memmem },
        .{ .lits = &.{ "cat", "dog", "bird" }, .kind = if (teddy.available) .teddy else .aho_corasick },
        .{ .lits = &.{ "a", "b", "c", "d" }, .kind = if (teddy.available) .teddy else .aho_corasick },
        .{ .lits = &big, .kind = .aho_corasick },
    };
    for (cases) |c| {
        var p = try Prefilter.init(gpa, c.lits, .leftmost_first);
        defer if (p) |*q| q.deinit(gpa);
        try testing.expectEqual(c.kind, if (p) |*q| q.kind() else null);
    }
}

test "prefilter find and prefix" {
    const gpa = testing.allocator;
    var p = (try Prefilter.init(gpa, &.{ "cat", "dog", "bird" }, .leftmost_first)).?;
    defer p.deinit(gpa);
    const hay = "a bird and a dog and a cat";
    try testing.expectEqual(Span{ .start = 2, .end = 6 }, p.find(hay, .{ .start = 0, .end = hay.len }).?);
    try testing.expectEqual(Span{ .start = 13, .end = 16 }, p.find(hay, .{ .start = 3, .end = hay.len }).?);
    try testing.expectEqual(@as(?Span, null), p.find(hay, .{ .start = 3, .end = 15 }));
    try testing.expectEqual(Span{ .start = 13, .end = 16 }, p.prefix(hay, .{ .start = 13, .end = hay.len }).?);
    try testing.expectEqual(@as(?Span, null), p.prefix(hay, .{ .start = 12, .end = hay.len }));
    try testing.expectEqual(teddy.available, p.isFast());
    try testing.expectEqual(@as(usize, 4), p.maxNeedleLen());
}

test "prefilter differential vs naive, every searcher kind" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_0007);
    const r = prng.random();
    var hbuf: [400]u8 = undefined;
    var lbuf: [120][10]u8 = undefined;
    var lits: [120][]const u8 = undefined;
    var seen_kinds: [6]bool = @splat(false);
    for (0..4000) |_| {
        const alpha: u16 = switch (r.uintLessThan(u8, 3)) {
            0 => 2,
            1 => 5,
            else => 256,
        };
        const hlen = r.uintLessThan(usize, 301);
        const hay = hbuf[r.uintLessThan(usize, 33)..][0..hlen];
        for (hay) |*b| b.* = @intCast(r.uintLessThan(u16, alpha));
        const nlits = switch (r.uintLessThan(u8, 4)) {
            0 => 1 + r.uintLessThan(usize, 3),
            1 => 1 + r.uintLessThan(usize, 10),
            2 => 1 + r.uintLessThan(usize, 64),
            else => 1 + r.uintLessThan(usize, 120),
        };
        const maxl: usize = if (r.boolean()) 1 else 1 + r.uintLessThan(usize, 10);
        for (0..nlits) |i| {
            const l = 1 + r.uintLessThan(usize, maxl);
            if (r.uintLessThan(u8, 3) == 0 and hlen >= l) {
                @memcpy(lbuf[i][0..l], hay[r.uintLessThan(usize, hlen - l + 1)..][0..l]);
            } else {
                for (lbuf[i][0..l]) |*b| b.* = @intCast(r.uintLessThan(u16, alpha));
            }
            lits[i] = lbuf[i][0..l];
        }
        var p = (try Prefilter.init(gpa, lits[0..nlits], .leftmost_first)).?;
        defer p.deinit(gpa);
        seen_kinds[@backingInt(p.kind())] = true;
        var s = r.uintLessThan(usize, hlen + 1);
        var e = r.uintLessThan(usize, hlen + 1);
        if (r.boolean()) {
            s = 0;
            e = hlen;
        } else if (s > e) std.mem.swap(usize, &s, &e);
        const span: Span = .{ .start = s, .end = e };
        // Literal sets may contain duplicates or prefixes of one another, so
        // compare against leftmost-first over the same literal order.
        testing.expectEqual(naiveFind(lits[0..nlits], hay, span), p.find(hay, span)) catch |err| {
            std.debug.print("kind={} span={any}\nhay={any}\nlits={any}\n", .{ p.kind(), span, hay, lits[0..nlits] });
            return err;
        };
        try testing.expectEqual(naivePrefix(lits[0..nlits], hay, span), p.prefix(hay, span));
    }
    for (seen_kinds, 0..) |k, i| {
        if (i == @backingInt(Prefilter.Kind.teddy) and !teddy.available) continue;
        try testing.expect(k);
    }
}

fn buildAndDrop(gpa: Allocator, lits: []const []const u8) !void {
    var p = (try Prefilter.init(gpa, lits, .leftmost_first)) orelse return;
    p.deinit(gpa);
}

test "prefilter and aho-corasick free everything on allocation failure" {
    const many = blk: {
        var a: [80][]const u8 = undefined;
        const words = [_][]const u8{ "alpha", "beta", "Gamma", "delta", "epsilon" };
        for (&a, 0..) |*x, i| x.* = words[i % words.len][0 .. 1 + i % 4];
        break :blk a;
    };
    try testing.checkAllAllocationFailures(testing.allocator, buildAndDrop, .{@as([]const []const u8, &many)});
    try testing.checkAllAllocationFailures(testing.allocator, buildAndDrop, .{@as([]const []const u8, &.{ "cat", "dog" })});
    const S = struct {
        fn ac(gpa: Allocator, ci: bool, limit: usize) !void {
            var a = try aho_corasick.AhoCorasick.init(gpa, &.{ "foo", "bar", "foobar", "x" }, .{ .ascii_case_insensitive = ci, .dfa_size_limit = limit, .kind = .all });
            a.deinit(gpa);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.ac, .{ true, 16 << 20 });
    try testing.checkAllAllocationFailures(testing.allocator, S.ac, .{ false, 0 });
}
