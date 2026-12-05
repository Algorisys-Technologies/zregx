//! Suite adapters for the meta engine, with engines switched off or starved
//! so every fallback path runs. See harness.zig.

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");
const meta = zregx.meta;

/// Which engine answered each search, and how often lazy caches cleared.
var engine_counts: [std.enums.values(meta.EngineKind).len]usize = @splat(0);
var lazy_clears: usize = 0;
/// Which strategy each regex was built with, and which answered searches.
var built_strategies: [std.enums.values(meta.StrategyKind).len]usize = @splat(0);
var answered_strategies: [std.enums.values(meta.StrategyKind).len]usize = @splat(0);
var quadratic_retries: usize = 0;

fn resetCounts() void {
    engine_counts = @splat(0);
    lazy_clears = 0;
    built_strategies = @splat(0);
    answered_strategies = @splat(0);
    quadratic_retries = 0;
}

/// False when `-Dsuite-filter` excluded every suite case: then there is
/// nothing to assert about which engines ran.
fn anySearched() bool {
    for (engine_counts) |n| if (n > 0) return true;
    return false;
}

fn printStrategyCounts(label: []const u8) void {
    if (@import("suite_options").filter == null) return;
    std.debug.print("[{s}] strategies built:", .{label});
    for (std.enums.values(meta.StrategyKind)) |k| std.debug.print(" {s}={d}", .{ @tagName(k), built_strategies[@backingInt(k)] });
    std.debug.print("; searches answered:", .{});
    for (std.enums.values(meta.StrategyKind)) |k| std.debug.print(" {s}={d}", .{ @tagName(k), answered_strategies[@backingInt(k)] });
    std.debug.print("; quadratic retries={d}\n", .{quadratic_retries});
}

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
            built_strategies[@backingInt(m.strategyKind())] += 1;
            return .{ .m = m, .cache = try m.createCache(gpa) };
        }
        pub fn deinit(self: *Self) void {
            if (self.cache.lazy) |*l| lazy_clears += l.fwd.clearCount() + l.rev.clearCount();
            quadratic_retries += self.cache.quadratic_retries;
            self.cache.deinit();
            self.m.destroy();
        }
        pub fn search(self: *Self, in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
            defer engine_counts[@backingInt(self.cache.last_engine)] += 1;
            defer answered_strategies[@backingInt(self.cache.last_strategy)] += 1;
            if (slots.len == 0 and in.earliest) {
                return if (self.m.isMatch(&self.cache, in)) 0 else null;
            }
            return self.m.searchSlots(&self.cache, in, slots);
        }
        pub fn which(self: *Self, in: h.Input, set: *h.PatternSet) error{Unsupported}!void {
            defer engine_counts[@backingInt(self.cache.last_engine)] += 1;
            self.m.whichOverlappingMatches(&self.cache, in, set);
        }
        pub fn overlapping(self: *Self, gpa: h.Allocator, in: h.Input, out: *std.ArrayList(zregx.Match)) error{ Unsupported, OutOfMemory }!void {
            var st: meta.OverlappingSpanState = .{};
            while (self.m.searchOverlappingSpan(&self.cache, in, &st)) |m| {
                engine_counts[@backingInt(self.cache.last_engine)] += 1;
                try out.append(gpa, m);
            }
        }
    };
}

test "suite: meta" {
    resetCounts();
    try h.runSuite(MetaAdapter("meta", .{}));
    printStrategyCounts("meta");
    // The suite has patterns for every reverse strategy; they must run
    // (checked only when the whole suite ran).
    const f = @import("suite_options").filter;
    if (f == null or std.mem.eql(u8, f.?, "/")) for ([_]meta.StrategyKind{ .reverse_anchored, .reverse_suffix, .reverse_inner }) |k| {
        try std.testing.expect(built_strategies[@backingInt(k)] > 0);
        try std.testing.expect(answered_strategies[@backingInt(k)] > 0);
    };
}

test "suite: meta without reverse strategies" {
    resetCounts();
    try h.runSuite(MetaAdapter("meta-noreverse", .{ .use_reverse_anchored = false, .use_reverse_suffix = false, .use_reverse_inner = false }));
    try std.testing.expectEqual(@as(usize, 0), built_strategies[@backingInt(meta.StrategyKind.reverse_anchored)] +
        built_strategies[@backingInt(meta.StrategyKind.reverse_suffix)] + built_strategies[@backingInt(meta.StrategyKind.reverse_inner)]);
}

test "suite: meta without lazy DFA" {
    try h.runSuite(MetaAdapter("meta-nolazy", .{ .use_lazy = false }));
}

test "suite: meta with a starved lazy DFA" {
    // The smallest cache the DFA accepts: clears and gives up constantly.
    resetCounts();
    try h.runSuite(MetaAdapter("meta-starved", .{ .lazy_cache_capacity = 0, .lazy_skip_cache_capacity_check = true }));
    // The point of this variant: the lazy DFA must run, clear its cache and
    // hand searches to other engines.
    if (anySearched()) {
        try std.testing.expect(engine_counts[@backingInt(meta.EngineKind.lazy)] > 0);
        try std.testing.expect(lazy_clears > 0);
    }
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

/// Random patterns shaped for the reverse strategies: a part without a
/// prefix literal, then a literal (suffix or inner), then maybe more, maybe
/// `$`. Parts overlap the literals' bytes often, so the safety proofs both
/// pass and fail.
fn reversePattern(r: std.Random, buf: *std.ArrayList(u8), gpa: h.Allocator) !void {
    const heads = [_][]const u8{ "\\w+", "[a-z]+", "[a-c]*", "\\d+", "[a-z]{1,3}", ".", "\\s", "(?:ab|c)+", "[^x]*", "\\w", "[a-y]+", "(?:\\w+|[.-]+)+", "x?", "[0-9a]+", "(?:..|b)" };
    const seps = [_][]const u8{ "", "", "\\s+", "\\s", "-", "[0-9]", "\\b", "\\s*", "[^a-z]" };
    const lits = [_][]const u8{ "xy", "abc", "ing", "-x-", "b", "ab", "xya", "Hol" };
    const tails = [_][]const u8{ "", "", "\\w+", "\\d", "$", "\\b", "[a-c]*", "\\s+\\w+", "(?m:$)", "(?:xy|z)", "a+$" };
    const lead = r.uintLessThan(u32, 8);
    if (lead == 0) try buf.appendSlice(gpa, "\\b");
    if (lead == 1) try buf.appendSlice(gpa, "\\s");
    const cap = r.boolean();
    if (cap) try buf.append(gpa, '(');
    try buf.appendSlice(gpa, heads[r.uintLessThan(usize, heads.len)]);
    if (r.uintLessThan(u32, 3) == 0) try buf.appendSlice(gpa, heads[r.uintLessThan(usize, heads.len)]);
    if (cap) try buf.append(gpa, ')');
    try buf.appendSlice(gpa, seps[r.uintLessThan(usize, seps.len)]);
    if (r.uintLessThan(u32, 4) == 0) {
        try buf.appendSlice(gpa, "(?:");
        try buf.appendSlice(gpa, lits[r.uintLessThan(usize, lits.len)]);
        try buf.append(gpa, '|');
        try buf.appendSlice(gpa, lits[r.uintLessThan(usize, lits.len)]);
        try buf.append(gpa, ')');
    } else try buf.appendSlice(gpa, lits[r.uintLessThan(usize, lits.len)]);
    try buf.appendSlice(gpa, tails[r.uintLessThan(usize, tails.len)]);
    // Sometimes a top-level alternation, as in `a-ing-ing|ing`.
    if (r.uintLessThan(u32, 6) == 0) {
        try buf.append(gpa, '|');
        try buf.appendSlice(gpa, lits[r.uintLessThan(usize, lits.len)]);
    }
}

test "meta reverse strategies agree with the PikeVM on random inputs" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eeded);
    const r = prng.random();
    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(gpa);
    var hay: std.ArrayList(u8) = .empty;
    defer hay.deinit(gpa);
    // Tokens: the literals, often, so there are many candidates.
    const tokens = [_][]const u8{ "xy", "abc", "ing", "-x-", "Hol", " ", " ", "a", "b", "c", "x", "1", "\n", "-", "ab", "zz", "\xc3\xa9" };
    var built: [std.enums.values(meta.StrategyKind).len]usize = @splat(0);
    var answered: [std.enums.values(meta.StrategyKind).len]usize = @splat(0);
    var retries: usize = 0;
    var searches: usize = 0;
    for (0..3000) |_| {
        pat.clearRetainingCapacity();
        try reversePattern(r, &pat, gpa);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const hir = zregx.syntax.parse(arena.allocator(), pat.items, .{}, null) catch continue;
        const fast = try meta.Meta.create(gpa, &.{hir}, .{});
        defer fast.destroy();
        const slow = try meta.Meta.create(gpa, &.{hir}, .{ .use_prefilter = false, .use_lazy = false, .use_onepass = false, .use_backtrack = false });
        defer slow.destroy();
        built[@backingInt(fast.strategyKind())] += 1;
        var fc = try fast.createCache(gpa);
        defer fc.deinit();
        var sc = try slow.createCache(gpa);
        defer sc.deinit();
        const slot_len = fast.groupInfo().slot_len;
        const fs = try gpa.alloc(?usize, slot_len);
        defer gpa.free(fs);
        const ss = try gpa.alloc(?usize, slot_len);
        defer gpa.free(ss);
        for (0..8) |_| {
            hay.clearRetainingCapacity();
            const ntok = r.uintAtMost(usize, 60);
            for (0..ntok) |_| try hay.appendSlice(gpa, tokens[r.uintLessThan(usize, tokens.len)]);
            const len = hay.items.len;
            // Mostly whole-haystack searches, so `$` patterns can match.
            const start = if (r.boolean()) 0 else r.uintAtMost(usize, len);
            const end = if (r.boolean()) len else r.intRangeAtMost(usize, start, len);
            var in = h.Input.init(hay.items).withSpan(.{ .start = start, .end = end });
            if (r.uintLessThan(u32, 8) == 0) in.anchored = .yes;
            searches += 1;
            const fm = fast.search(&fc, in);
            answered[@backingInt(fc.last_strategy)] += 1;
            const sm = slow.search(&sc, in);
            const fmatch = fast.isMatch(&fc, in);
            answered[@backingInt(fc.last_strategy)] += 1;
            @memset(fs, null);
            @memset(ss, null);
            const fp = fast.searchSlots(&fc, in, fs);
            answered[@backingInt(fc.last_strategy)] += 1;
            const sp = slow.searchSlots(&sc, in, ss);
            const same = std.meta.eql(fm, sm) and fmatch == (sm != null) and fp == sp and std.mem.eql(?usize, fs, ss);
            if (!same) {
                std.debug.print("mismatch ({s}): pattern {s} haystack {f} span {d}..{d} anchored={}\n  fast {any} is_match={} slow {any}\n  fast slots {any}\n  slow slots {any}\n", .{ @tagName(fast.strategyKind()), pat.items, std.zig.fmtString(hay.items), start, end, in.anchored.isAnchored(), fm, fmatch, sm, fs, ss });
                return error.Mismatch;
            }
        }
        retries += fc.quadratic_retries;
    }
    if (@import("suite_options").filter != null) {
        std.debug.print("[meta-reverse-random] searches={d} (x3 calls) built:", .{searches});
        for (std.enums.values(meta.StrategyKind)) |k| std.debug.print(" {s}={d}", .{ @tagName(k), built[@backingInt(k)] });
        std.debug.print("; answered:", .{});
        for (std.enums.values(meta.StrategyKind)) |k| std.debug.print(" {s}={d}", .{ @tagName(k), answered[@backingInt(k)] });
        std.debug.print("; quadratic retries={d}\n", .{retries});
    }
    for ([_]meta.StrategyKind{ .reverse_anchored, .reverse_suffix, .reverse_inner }) |k| {
        try std.testing.expect(built[@backingInt(k)] > 100);
        try std.testing.expect(answered[@backingInt(k)] > 1000);
    }
    try std.testing.expect(retries > 0);
}
