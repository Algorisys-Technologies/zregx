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
