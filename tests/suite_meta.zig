//! Suite adapters for the meta engine, with engines switched off or starved
//! so every fallback path runs. See harness.zig.

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");
const meta = zregx.meta;

/// Which engine answered each search, and how often lazy caches cleared.
var engine_counts: [std.enums.values(meta.EngineKind).len]usize = @splat(0);
var lazy_clears: usize = 0;

fn MetaAdapter(comptime label: []const u8, comptime config: meta.Config) type {
    return struct {
        pub const name = label;
        const Self = @This();
        m: *meta.Meta,
        cache: meta.Cache,

        pub fn build(gpa: h.Allocator, t: *const h.Test, nfa: *const h.NFA) !?Self {
            _ = nfa;
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const hirs = try arena.allocator().alloc(zregx.syntax.Hir, t.regexes.len);
            for (t.regexes, 0..) |p, i| hirs[i] = try zregx.syntax.parse(arena.allocator(), p, t.syntaxConfig(), null);
            var c = config;
            c.match_kind = t.matchKind().?;
            c.utf8 = t.utf8;
            c.line_terminator = t.line_terminator;
            const m = try meta.Meta.create(gpa, hirs, c);
            errdefer m.destroy();
            return .{ .m = m, .cache = try m.createCache(gpa) };
        }
        pub fn deinit(self: *Self) void {
            if (self.cache.lazy) |*l| lazy_clears += l.fwd.clearCount() + l.rev.clearCount();
            self.cache.deinit();
            self.m.destroy();
        }
        pub fn search(self: *Self, in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
            defer engine_counts[@backingInt(self.cache.last_engine)] += 1;
            if (slots.len == 0 and in.earliest) {
                return if (self.m.isMatch(&self.cache, in)) 0 else null;
            }
            return self.m.searchSlots(&self.cache, in, slots);
        }
        pub fn which(self: *Self, in: h.Input, set: *h.PatternSet) error{Unsupported}!void {
            self.m.whichOverlappingMatches(&self.cache, in, set);
        }
    };
}

test "suite: meta" {
    try h.runSuite(MetaAdapter("meta", .{}));
}

test "suite: meta without lazy DFA" {
    try h.runSuite(MetaAdapter("meta-nolazy", .{ .use_lazy = false }));
}

test "suite: meta with a starved lazy DFA" {
    // The smallest cache the DFA accepts: clears and gives up constantly.
    engine_counts = @splat(0);
    lazy_clears = 0;
    try h.runSuite(MetaAdapter("meta-starved", .{ .lazy_cache_capacity = 0, .lazy_skip_cache_capacity_check = true }));
    // The point of this variant: the lazy DFA must run, clear its cache and
    // hand searches to other engines.
    try std.testing.expect(engine_counts[@backingInt(meta.EngineKind.lazy)] > 0);
    try std.testing.expect(lazy_clears > 0);
    if (@import("suite_options").filter != null) {
        std.debug.print("[meta-starved] answered by:", .{});
        for (std.enums.values(meta.EngineKind)) |k| std.debug.print(" {s}={d}", .{ @tagName(k), engine_counts[@backingInt(k)] });
        std.debug.print("; lazy cache clears={d}\n", .{lazy_clears});
    }
}

test "suite: meta with PikeVM only" {
    try h.runSuite(MetaAdapter("meta-pikevm", .{ .use_lazy = false, .use_onepass = false, .use_backtrack = false }));
}

/// Random patterns rich in literals, so prefilters are built and jump often.
fn randomPattern(r: std.Random, buf: *std.ArrayList(u8), gpa: h.Allocator, depth: u32) !void {
    const atoms = [_][]const u8{ "ab", "abc", "ba", "cab", "a", "b", "c", "[ab]", "[^c]", "\\w", "\\s", "\\b", "^", "$", "(?m:^)", ".", "" };
    const n = r.intRangeAtMost(u32, 1, 4);
    for (0..n) |_| {
        switch (r.uintLessThan(u32, if (depth < 2) 10 else 6)) {
            0...5 => try buf.appendSlice(gpa, atoms[r.uintLessThan(usize, atoms.len)]),
            6, 7 => {
                try buf.append(gpa, '(');
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, '|');
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, ')');
            },
            else => {
                try buf.appendSlice(gpa, "(?:");
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, ')');
                const reps = [_][]const u8{ "*", "+", "?", "{2}", "{1,3}", "+?" };
                try buf.appendSlice(gpa, reps[r.uintLessThan(usize, reps.len)]);
            },
        }
    }
}

test "meta with literals agrees with the PikeVM on random inputs" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xfeed);
    const r = prng.random();
    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(gpa);
    var hay: [300]u8 = undefined;
    const alphabet = "abcc  \nxyz-";
    var with_prefilter: usize = 0;
    var pure: usize = 0;
    var searches: usize = 0;
    for (0..1500) |_| {
        pat.clearRetainingCapacity();
        try randomPattern(r, &pat, gpa, 0);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const hir = zregx.syntax.parse(arena.allocator(), pat.items, .{}, null) catch continue;
        const fast = try meta.Meta.create(gpa, &.{hir}, .{});
        defer fast.destroy();
        const slow = try meta.Meta.create(gpa, &.{hir}, .{ .use_prefilter = false, .use_lazy = false, .use_onepass = false, .use_backtrack = false });
        defer slow.destroy();
        if (fast.prefilter != null) with_prefilter += 1;
        if (fast.pure_literal) pure += 1;
        var fc = try fast.createCache(gpa);
        defer fc.deinit();
        var sc = try slow.createCache(gpa);
        defer sc.deinit();
        const slot_len = fast.groupInfo().slot_len;
        const fs = try gpa.alloc(?usize, slot_len);
        defer gpa.free(fs);
        const ss = try gpa.alloc(?usize, slot_len);
        defer gpa.free(ss);
        for (0..6) |_| {
            const len = r.uintAtMost(usize, hay.len);
            for (hay[0..len]) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
            const start = r.uintAtMost(usize, len);
            const end = r.intRangeAtMost(usize, start, len);
            var in = h.Input.init(hay[0..len]).withSpan(.{ .start = start, .end = end });
            if (r.uintLessThan(u32, 5) == 0) in.anchored = .yes;
            searches += 1;
            const fm = fast.search(&fc, in);
            const sm = slow.search(&sc, in);
            const fmatch = fast.isMatch(&fc, in);
            @memset(fs, null);
            @memset(ss, null);
            const fp = fast.searchSlots(&fc, in, fs);
            const sp = slow.searchSlots(&sc, in, ss);
            const same = std.meta.eql(fm, sm) and fmatch == (sm != null) and fp == sp and std.mem.eql(?usize, fs, ss);
            if (!same) {
                std.debug.print("mismatch: pattern {s} haystack {f} span {d}..{d} anchored={}\n  fast {any} slow {any}\n", .{ pat.items, std.zig.fmtString(hay[0..len]), start, end, in.anchored.isAnchored(), fm, sm });
                return error.Mismatch;
            }
        }
    }
    if (@import("suite_options").filter != null) {
        std.debug.print("[meta-random] searches={d} patterns_with_prefilter={d} pure_literal={d}\n", .{ searches, with_prefilter, pure });
    }
    try std.testing.expect(with_prefilter > 200);
}
