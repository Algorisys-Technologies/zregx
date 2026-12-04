//! Suite adapter for the bounded backtracker (see harness.zig), and a
//! differential test of the backtracker and one-pass DFA against the
//! PikeVM on random small patterns.

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");

const bt_mod = zregx.engine.backtrack;
const onepass = zregx.engine.onepass;

const BacktrackAdapter = struct {
    pub const name = "backtrack";
    bt: bt_mod.BoundedBacktracker,
    cache: bt_mod.Cache,
    /// The backtracker only does leftmost-first searches, and it does not
    /// report the earliest match end (as in Rust, where these tests are
    /// skipped). A plain "is there a match" check is still valid.
    bounds_supported: bool,

    pub fn build(gpa: h.Allocator, t: *const h.Test, nfa: *const h.NFA) !?BacktrackAdapter {
        const bt: bt_mod.BoundedBacktracker = .{ .nfa = nfa };
        return .{
            .bt = bt,
            .cache = try bt.createCache(gpa),
            .bounds_supported = t.matchKind().? == .leftmost_first and !t.isEarliest(),
        };
    }
    pub fn deinit(self: *BacktrackAdapter) void {
        self.cache.deinit();
    }
    pub fn search(self: *BacktrackAdapter, in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
        if (slots.len > 0 and !self.bounds_supported) return error.Unsupported;
        return self.bt.searchSlots(&self.cache, in, slots) catch |e| switch (e) {
            // The span needs more visited bits than the budget allows.
            error.HaystackTooLong => error.Unsupported,
            error.OutOfMemory => @panic("OOM"),
        };
    }
};

test "suite: backtrack" {
    try h.runSuite(BacktrackAdapter);
}

// ---- differential test ----------------------------------------------------

/// Random pattern from a tiny grammar: literals over {a,b}, classes,
/// alternation, groups, repetition (greedy and lazy) and `^ $ \b`.
pub const Gen = struct {
    r: std.Random,
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn put(self: *Gen, s: []const u8) void {
        if (self.len + s.len > self.buf.len) return;
        @memcpy(self.buf[self.len..][0..s.len], s);
        self.len += s.len;
    }

    pub fn pattern(self: *Gen) []const u8 {
        self.len = 0;
        self.alt(3);
        return self.buf[0..self.len];
    }

    fn alt(self: *Gen, depth: u32) void {
        const n = 1 + self.r.uintLessThan(u32, if (depth > 0) 3 else 1);
        for (0..n) |i| {
            if (i > 0) self.put("|");
            self.concat(depth);
        }
    }

    fn concat(self: *Gen, depth: u32) void {
        const n = self.r.uintLessThan(u32, 4);
        for (0..n) |_| self.repeat(depth);
    }

    fn repeat(self: *Gen, depth: u32) void {
        self.atom(depth);
        const ops = [_][]const u8{ "", "", "", "*", "+", "?", "{1,2}", "{2}", "{0,3}", "{2,}" };
        const op = ops[self.r.uintLessThan(usize, ops.len)];
        self.put(op);
        if (op.len > 0 and self.r.uintLessThan(u32, 3) == 0) self.put("?");
    }

    fn atom(self: *Gen, depth: u32) void {
        const k = self.r.uintLessThan(u32, if (depth > 0) 12 else 9);
        switch (k) {
            0, 1, 2 => self.put("a"),
            3, 4 => self.put("b"),
            5 => self.put(([_][]const u8{ "[ab]", "[^a]", "[a-b]", "." })[self.r.uintLessThan(usize, 4)]),
            6 => self.put("^"),
            7 => self.put("$"),
            8 => self.put(([_][]const u8{ "\\b", "\\B" })[self.r.uintLessThan(usize, 2)]),
            9 => {
                self.put("(?:");
                self.alt(depth - 1);
                self.put(")");
            },
            else => {
                self.put("(");
                self.alt(depth - 1);
                self.put(")");
            },
        }
    }

    pub fn haystack(self: *Gen, out: []u8) []u8 {
        const n = self.r.uintLessThan(usize, out.len + 1);
        const alphabet = "aab b-";
        for (out[0..n]) |*c| c.* = alphabet[self.r.uintLessThan(usize, alphabet.len)];
        return out[0..n];
    }
};

pub const DiffStats = struct {
    cases: usize = 0,
    searches: usize = 0,
    onepass_built: usize = 0,
    onepass_searches: usize = 0,
};

fn expectSame(pattern: []const u8, hay: []const u8, in: h.Input, what: []const u8, want_pid: ?h.PatternID, want: []const ?usize, got_pid: ?h.PatternID, got: []const ?usize) !void {
    if (want_pid == got_pid and std.mem.eql(?usize, want, got)) return;
    std.debug.print("differential mismatch ({s}): pattern={s} haystack=\"{s}\" span=[{d},{d}] anchored={} earliest={}\n  pikevm: {?d} {any}\n  engine: {?d} {any}\n", .{ what, pattern, hay, in.span.start, in.span.end, in.anchored != .no, in.earliest, want_pid, want, got_pid, got });
    return error.DifferentialMismatch;
}

/// Run `cases` random patterns, each on several haystacks, spans and
/// search modes, and compare every engine with the PikeVM.
pub fn differential(seed: u64, cases: usize, stats: *DiffStats) !void {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    var gen: Gen = .{ .r = prng.random() };
    var hay_buf: [12]u8 = undefined;
    for (0..cases) |_| {
        const pattern = gen.pattern();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const hir = zregx.syntax.parse(arena.allocator(), pattern, .{}, null) catch continue;
        var nfa = zregx.nfa.compile(gpa, &.{hir}, .{}) catch continue;
        defer nfa.deinit();
        stats.cases += 1;

        const vm: zregx.PikeVM = .{ .nfa = &nfa };
        var vc = try vm.createCache(gpa);
        defer vc.deinit();
        const bt: bt_mod.BoundedBacktracker = .{ .nfa = &nfa };
        var bc = try bt.createCache(gpa);
        defer bc.deinit();
        var dfa: ?onepass.DFA = onepass.DFA.build(gpa, &nfa, .{}) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => null,
        };
        defer if (dfa) |*d| d.deinit();
        var dfa_all: ?onepass.DFA = if (dfa != null) try onepass.DFA.build(gpa, &nfa, .{ .match_kind = .all }) else null;
        defer if (dfa_all) |*d| d.deinit();
        const vm_all: zregx.PikeVM = .{ .nfa = &nfa, .match_kind = .all };
        var dc: ?onepass.Cache = if (dfa) |*d| try d.createCache(gpa) else null;
        defer if (dc) |*c| c.deinit();
        if (dfa != null) stats.onepass_built += 1;

        const n = nfa.group_info.slot_len;
        const want = try gpa.alloc(?usize, n);
        defer gpa.free(want);
        const got = try gpa.alloc(?usize, n);
        defer gpa.free(got);

        for (0..4) |_| {
            const hay = gen.haystack(&hay_buf);
            const s = gen.r.uintAtMost(usize, hay.len);
            const e = s + gen.r.uintAtMost(usize, hay.len - s);
            for ([_]bool{ false, true }) |anchored| {
                for ([_]bool{ false, true }) |earliest| {
                    var in = h.Input.init(hay).withSpan(.{ .start = s, .end = e }).withEarliest(earliest);
                    if (anchored) in.anchored = .yes;
                    // Slot counts: none, implicit only, all.
                    for ([_]usize{ 0, 2, n }) |k| {
                        stats.searches += 1;
                        @memset(want, null);
                        @memset(got, null);
                        const wp = vm.searchSlots(&vc, in, want[0..k]);
                        if (!earliest) {
                            const gp = try bt.searchSlots(&bc, in, got[0..k]);
                            try expectSame(pattern, hay, in, "backtrack", wp, want[0..k], gp, got[0..k]);
                        } else {
                            // The backtracker reports the leftmost-first
                            // match, not the earliest end; only existence
                            // must agree.
                            const gp = try bt.searchSlots(&bc, in, got[0..0]);
                            try std.testing.expectEqual(wp != null, gp != null);
                        }
                        if (dfa) |*d| if (anchored) {
                            stats.onepass_searches += 2;
                            @memset(got, null);
                            const gp = try d.searchSlots(&dc.?, in, got[0..k]);
                            try expectSame(pattern, hay, in, "onepass", wp, want[0..k], gp, got[0..k]);
                            @memset(want, null);
                            @memset(got, null);
                            const wa = vm_all.searchSlots(&vc, in, want[0..k]);
                            const ga = try dfa_all.?.searchSlots(&dc.?, in, got[0..k]);
                            try expectSame(pattern, hay, in, "onepass match_kind=all", wa, want[0..k], ga, got[0..k]);
                        };
                    }
                }
            }
        }
    }
}

test "differential: backtrack and onepass agree with pikevm" {
    var stats: DiffStats = .{};
    for ([_]u64{ 1, 2, 3, 0xdecafbad }) |seed| try differential(seed, 1000, &stats);
    std.debug.print("\n[differential] patterns={d} searches={d} onepass_built={d} onepass_searches={d}\n", .{ stats.cases, stats.searches, stats.onepass_built, stats.onepass_searches });
    try std.testing.expect(stats.onepass_built > 100);
}
