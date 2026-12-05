//! Randomized tests for the full DFAs: every representation agrees with
//! the PikeVM, and corrupted serialized DFAs never crash.

const std = @import("std");
const core = @import("../../core.zig");
const dfa = @import("dfa.zig");
const regex = @import("regex.zig");
const syntax = @import("../../syntax/syntax.zig");
const nfa_mod = @import("../../nfa/nfa.zig");
const PikeVM = @import("../pikevm.zig").PikeVM;

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Input = core.Input;

/// A random pattern over a tiny alphabet, so matches are frequent. Same
/// generator as the lazy DFA's test.
fn randomPattern(r: std.Random, buf: *std.ArrayList(u8), gpa: Allocator, depth: u32) !void {
    const atoms = [_][]const u8{ "a", "b", "c", ".", "[ab]", "[^a]", "\\w", "\\W", "^", "$", "\\b", "\\B", "(?m:^)", "(?m:$)", "\\s", "", "(?-u:\\b)", "\\b{end}", "(?R-u:$)" };
    const n = r.intRangeAtMost(u32, 1, 4);
    for (0..n) |_| {
        const choice = r.uintLessThan(u32, if (depth < 3) 10 else 6);
        switch (choice) {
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
                const reps = [_][]const u8{ "*", "+", "?", "{2}", "{1,3}", "*?", "+?", "??" };
                try buf.appendSlice(gpa, reps[r.uintLessThan(usize, reps.len)]);
            },
        }
    }
}

/// Every way to hold a DFA regex, built from one pattern set.
const Variants = struct {
    dense: regex.DenseRegex,
    minimal: regex.DenseRegex,
    sparse: regex.SparseRegex,
    dense_bytes: []align(dfa.serialize_alignment) u8,
    sparse_bytes: []align(dfa.serialize_alignment) u8,
    dense_loaded: regex.DenseRegex,
    sparse_loaded: regex.SparseRegex,

    fn init(gpa: Allocator, hirs: []const syntax.Hir, kind: core.MatchKind) !?Variants {
        const nc: nfa_mod.Config = .{};
        const limits: dfa.Config = .{ .dfa_size_limit = 1 << 20, .determinize_size_limit = 1 << 20 };
        var d = regex.buildDenseFromHirs(gpa, hirs, nc, kind, limits) catch |e| switch (e) {
            error.DfaTooBig, error.DeterminizeTooBig => return null,
            else => return e,
        };
        errdefer d.deinit();
        var mc = limits;
        mc.minimize = true;
        var m = try regex.buildDenseFromHirs(gpa, hirs, nc, kind, mc);
        errdefer m.deinit();
        // Sparse from the minimized one, serialized from both kinds.
        var s = try regex.toSparse(gpa, &m);
        errdefer s.deinit();
        const db = try d.toBytes(gpa);
        errdefer gpa.free(db);
        const sb = try s.toBytes(gpa);
        errdefer gpa.free(sb);
        return .{
            .dense = d,
            .minimal = m,
            .sparse = s,
            .dense_bytes = db,
            .sparse_bytes = sb,
            .dense_loaded = try regex.denseFromBytes(db),
            .sparse_loaded = try regex.sparseFromBytes(gpa, sb),
        };
    }

    fn deinit(v: *Variants, gpa: Allocator) void {
        v.dense.deinit();
        v.minimal.deinit();
        v.sparse.deinit();
        gpa.free(v.dense_bytes);
        gpa.free(v.sparse_bytes);
    }
};

test "full dfas agree with the pikevm on random patterns" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xdfa5eed);
    const r = prng.random();
    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(gpa);
    var hay: [48]u8 = undefined;
    // ASCII only, so a Unicode `\b` never makes the DFA quit; plus a
    // multi-byte character for the UTF-8 empty-match rules in a few runs.
    const alphabet = "aabbc \n\r-";
    var checked: usize = 0;
    var built: usize = 0;
    var smaller: usize = 0;
    for (0..700) |iter| {
        pat.clearRetainingCapacity();
        try randomPattern(r, &pat, gpa, 0);
        const two = r.uintLessThan(u32, 4) == 0;
        const split = pat.items.len;
        if (two) try randomPattern(r, &pat, gpa, 0);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var hirs: [2]syntax.Hir = undefined;
        const np: usize = if (two) 2 else 1;
        hirs[0] = syntax.parse(arena.allocator(), pat.items[0..split], .{}, null) catch continue;
        if (two) hirs[1] = syntax.parse(arena.allocator(), pat.items[split..], .{}, null) catch continue;
        const kind: core.MatchKind = if (iter % 5 == 4) .all else .leftmost_first;

        var v = (try Variants.init(gpa, hirs[0..np], kind)) orelse continue;
        defer v.deinit(gpa);
        built += 1;
        if (v.minimal.fwd.stateLen() < v.dense.fwd.stateLen()) smaller += 1;
        var nfa = try nfa_mod.compile(gpa, hirs[0..np], .{});
        defer nfa.deinit();
        const vm: PikeVM = .{ .nfa = &nfa, .match_kind = kind };
        var vcache = try vm.createCache(gpa);
        defer vcache.deinit();
        var want_set = try core.PatternSet.init(gpa, np);
        defer want_set.deinit(gpa);
        var got_set = try core.PatternSet.init(gpa, np);
        defer got_set.deinit(gpa);

        for (0..8) |_| {
            var len = r.uintAtMost(usize, hay.len - 2);
            for (hay[0..len]) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
            if (r.uintLessThan(u32, 8) == 0 and len >= 2) {
                hay[len - 2] = 0xC3;
                hay[len - 1] = 0xA9;
            }
            if (r.uintLessThan(u32, 8) == 0) {
                // A trailing 2-byte character (no word bytes in it).
                hay[len] = 0xC2;
                hay[len + 1] = 0xA0;
                len += 2;
            }
            const start = r.uintAtMost(usize, len);
            const end = r.intRangeAtMost(usize, start, len);
            var in = Input.init(hay[0..len]).withSpan(.{ .start = start, .end = end });
            if (r.uintLessThan(u32, 4) == 0) in.anchored = .yes;

            var slots: [4]?usize = @splat(null);
            const want_pid = vm.searchSlots(&vcache, in, slots[0 .. 2 * np]);
            const want: ?core.Match = if (want_pid) |p| .{ .pattern = p, .span = .{ .start = slots[2 * p].?, .end = slots[2 * p + 1].? } } else null;
            want_set.clear();
            vm.whichOverlappingMatches(&vcache, in, &want_set);

            inline for (.{ "dense", "minimal", "sparse", "dense_loaded", "sparse_loaded" }) |field| {
                const re = &@field(v, field);
                // error.Quit: a non-ASCII byte next to a Unicode \b, so
                // the DFA has no answer.
                if (re.search(in)) |got| {
                    checked += 1;
                    // With `MatchKind.all`, which match a non-overlapping
                    // search reports is engine-specific (as in Rust); only
                    // whether there is one is comparable.
                    const same = if (kind == .all) (want == null) == (got == null) else std.meta.eql(want, got);
                    if (!same) {
                        std.debug.print("{s} mismatch: patterns {s} | {s} ({s}) haystack {f} span {d}..{d} anchored={}\n  pikevm {any}\n  dfa    {any}\n", .{ field, pat.items[0..split], pat.items[split..], @tagName(kind), std.zig.fmtString(hay[0..len]), start, end, in.anchored.isAnchored(), want, got });
                        return error.Mismatch;
                    }
                } else |e| if (e != error.Quit) return e;
                got_set.clear();
                const which_ok = if (re.whichOverlapping(in, &got_set)) true else |_| false;
                if (which_ok and kind == .all and !in.anchored.isAnchored()) {
                    for (0..np) |p| {
                        if (got_set.contains(@intCast(p)) != want_set.contains(@intCast(p))) {
                            std.debug.print("{s} which mismatch: patterns {s} | {s} haystack {f} span {d}..{d}\n", .{ field, pat.items[0..split], pat.items[split..], std.zig.fmtString(hay[0..len]), start, end });
                            return error.Mismatch;
                        }
                    }
                }
            }
        }
    }
    try testing.expect(built > 400);
    try testing.expect(checked > 10000);
    try testing.expect(smaller > 50);
}

test "corrupted serialized dfas are rejected or search safely" {
    const gpa = testing.allocator;
    const patterns = [_][]const []const u8{
        &.{"[a-z]+ing\\b"},
        &.{ "foo[0-9]+", "(?m:^bar$)", "\\bqu+x\\b" },
        &.{"(?i)hello|w(or)+ld"},
        &.{"a*"},
    };
    var prng = std.Random.DefaultPrng.init(0xbad5eed);
    const r = prng.random();
    const hays = [_][]const u8{ "", "foo12 bar\nquux", "say HELLO worororld", "singing \u{e9}x", "aaaa" };
    var loaded: usize = 0;
    var rejected: usize = 0;
    for (patterns) |ps| {
        var re = try regex.buildDense(gpa, ps, .{ .dfa = .{ .minimize = true } });
        defer re.deinit();
        var sp = try regex.toSparse(gpa, &re);
        defer sp.deinit();
        const good = [2][]align(dfa.serialize_alignment) u8{ try re.toBytes(gpa), try sp.toBytes(gpa) };
        defer for (good) |g| gpa.free(g);
        for (good, 0..) |g, which| {
            const buf = try gpa.alignedAlloc(u8, .fromByteUnits(dfa.serialize_alignment), g.len);
            defer gpa.free(buf);
            for (0..2500) |_| {
                @memcpy(buf, g);
                var len = g.len;
                switch (r.uintLessThan(u32, 5)) {
                    // Flip a few random bits anywhere.
                    0, 1 => for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
                        buf[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3);
                    },
                    // Overwrite a random u32 with a random or boundary value.
                    2 => {
                        const at = r.uintLessThan(usize, len / 4) * 4;
                        const vals = [_]u32{ 0, 1, 4, 0xFF, 0x100, 0xFFFF_FFFF, 0x8000_0000, r.int(u32) };
                        std.mem.writeInt(u32, buf[at..][0..4], vals[r.uintLessThan(usize, vals.len)], .little);
                    },
                    // Corrupt the header area specifically.
                    3 => buf[r.uintLessThan(usize, @min(len, 400))] = r.int(u8),
                    // Truncate.
                    else => len = r.uintLessThan(usize, len),
                }
                const ok = if (which == 0) blk: {
                    const l = regex.denseFromBytes(buf[0..len]) catch break :blk false;
                    try exercise(regex.DenseRegex, &l, &hays, r);
                    break :blk true;
                } else blk: {
                    const l = regex.sparseFromBytes(gpa, buf[0..len]) catch |e| switch (e) {
                        error.OutOfMemory => return e,
                        else => break :blk false,
                    };
                    try exercise(regex.SparseRegex, &l, &hays, r);
                    break :blk true;
                };
                if (ok) loaded += 1 else rejected += 1;
            }
        }
    }
    // Most corruptions are caught; the rest must at least search safely.
    try testing.expect(rejected > 10000);
    try testing.expect(loaded > 0);
}

/// Run every search on a loaded (maybe nonsensical) DFA: it may return
/// anything, but must not crash or loop.
fn exercise(comptime R: type, re: *const R, hays: []const []const u8, r: std.Random) !void {
    // A corrupted pattern count can be huge; `which` needs a set that big.
    const can_which = re.patternLen() <= 64;
    var set = try core.PatternSet.init(testing.allocator, 64);
    defer set.deinit(testing.allocator);
    for (hays) |h| {
        const in = Input.init(h);
        _ = re.search(in) catch {};
        _ = re.isMatchInput(in) catch {};
        _ = re.search(in.withAnchored(.yes)) catch {};
        _ = re.search(in.withAnchored(.{ .pattern = r.uintLessThan(u32, 4) })) catch {};
        if (can_which) re.whichOverlapping(in, &set) catch {};
        var it = re.findIter(h);
        var n: usize = 0;
        while (it.next() catch null) |_| : (n += 1) {
            if (n > h.len + 1) return error.IteratorRunaway;
        }
    }
}
