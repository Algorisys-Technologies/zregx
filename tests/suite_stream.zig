//! Stream mode (src/stream/) against a brute-force oracle and the Rust
//! suite.
//!
//! The oracle runs a plain NFA simulation from every start offset over the
//! whole haystack, so it knows nothing of chunks, DFAs or look-ahead
//! windows. A stream must report exactly its (pattern, end, leftmost
//! start) triples however the haystack is split.

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");
const stream = zregx.stream;

const testing = std.testing;
const Allocator = std.mem.Allocator;

const fz = @import("fuzz_stream.zig");
const Report = fz.Report;
const Collector = fz.Collector;
const oracle = fz.oracle;
const expectReports = fz.expectReports;

/// Scan `hay` in random chunks (empty and 1-byte chunks included).
pub fn scanChunked(db: *const stream.StreamDatabase, scratch: *stream.Scratch, r: std.Random, hay: []const u8, c: *Collector) !stream.Status {
    var s = db.openStream(testing.allocator);
    defer s.deinit();
    var i: usize = 0;
    while (i < hay.len) {
        const len = switch (r.uintLessThan(u8, 5)) {
            0 => 0,
            1 => 1,
            2 => r.uintAtMost(usize, 3),
            else => r.uintAtMost(usize, hay.len - i),
        };
        const n = @min(len, hay.len - i);
        if (try s.scan(scratch, hay[i .. i + n], c, Collector.onMatch) == .stopped) return .stopped;
        i += n;
        try testing.expectEqual(@as(u64, i), s.bytesScanned());
    }
    if (db.dfa != null and s.mode == .nfa) dfa_fallbacks += 1;
    return s.finish(scratch, c, Collector.onMatch);
}

/// Streams that started on the DFA and moved to the NFA simulation.
var dfa_fallbacks: usize = 0;

/// A random pattern over a tiny alphabet, so matches are frequent.
pub fn randomPattern(r: std.Random, buf: *std.ArrayList(u8), gpa: Allocator, depth: u32) !void {
    const atoms = [_][]const u8{
        "a",       "b",          "c",         ".",         "[ab]",     "[^a]",    "\\w",      "\\W",
        "^",       "$",          "\\b",       "\\B",       "(?m:^)",   "(?m:$)",  "\\s",      "",
        "é",       "\\A",        "\\z",       "(?-u:\\b)", "(?Rm:^)",  "(?Rm:$)", "\\b{start}", "\\b{end}",
        "\\pL",    "(?-u:\\B)",  "\\b{start-half}", "\\b{end-half}", "(?i)k", "[\\x00-\\x7f]",
    };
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
                const reps = [_][]const u8{ "*", "+", "?", "{2}", "{1,3}", "*?" };
                try buf.appendSlice(gpa, reps[r.uintLessThan(usize, reps.len)]);
            },
        }
    }
}

/// Fill `hay` from an alphabet with multi-byte and invalid UTF-8.
pub fn randomHaystack(r: std.Random, hay: []u8) []u8 {
    const pieces = [_][]const u8{ "a", "a", "b", "b", "c", " ", "\n", "\r", "-", "é", "K", "\u{212a}", "\xff", "\xce", "\xb2", "_" };
    var len: usize = 0;
    const want = r.uintAtMost(usize, hay.len);
    while (len < want) {
        const p = pieces[r.uintLessThan(usize, pieces.len)];
        if (len + p.len > hay.len) break;
        @memcpy(hay[len..][0..p.len], p);
        len += p.len;
    }
    return hay[0..len];
}

test "stream: random patterns and splits agree with the oracle" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x57ea);
    const r = prng.random();
    var bufs: [3]std.ArrayList(u8) = .{ .empty, .empty, .empty };
    defer for (&bufs) |*b| b.deinit(gpa);
    var hay_buf: [48]u8 = undefined;
    var cases: usize = 0;
    var mode_counts: [3]usize = .{ 0, 0, 0 };
    var reports: usize = 0;
    for (0..1200) |iter| {
        const npat = r.intRangeAtMost(usize, 1, 3);
        var pats: [3][]const u8 = undefined;
        for (0..npat) |i| {
            bufs[i].clearRetainingCapacity();
            try randomPattern(r, &bufs[i], gpa, 0);
            pats[i] = bufs[i].items;
        }
        // 0: DFA (falls back to the NFA on quit), 1: NFA only, 2: SOM.
        const mode = iter % 3;
        const unicode = r.uintLessThan(u8, 4) != 0;
        const opts: stream.Options = .{
            .unicode = unicode,
            .utf8 = unicode or r.boolean(),
            .multi_line = r.uintLessThan(u8, 4) == 0,
            .crlf = r.uintLessThan(u8, 4) == 0,
            .case_insensitive = r.uintLessThan(u8, 4) == 0,
            .use_dfa = mode == 0,
            .som_leftmost = mode == 2,
            // A tiny cache in some runs, to make the DFA clear and give up.
            .dfa_cache_capacity = if (r.boolean()) 1 else 1 << 20,
        };
        const db = stream.StreamDatabase.compileMany(gpa, pats[0..npat], opts) catch |e| switch (e) {
            error.InvalidPattern => continue,
            else => return e,
        };
        defer db.destroy();
        var scratch = try db.createScratch(gpa);
        defer scratch.deinit();
        for (0..6) |_| {
            const hay = randomHaystack(r, &hay_buf);
            const want = try oracle(gpa, pats[0..npat], opts, hay);
            defer gpa.free(want);
            for (0..3) |_| {
                var c: Collector = .{ .gpa = gpa };
                defer c.deinit();
                _ = try scanChunked(db, &scratch, r, hay, &c);
                try testing.expect(!c.out_of_order);
                expectReports(want, c.sorted()) catch |e| {
                    std.debug.print("patterns:", .{});
                    for (pats[0..npat]) |p| std.debug.print(" {f}", .{std.json.fmt(p, .{})});
                    std.debug.print(" haystack {f} mode {d}\n", .{ std.zig.fmtString(hay), mode });
                    return e;
                };
                reports += want.len;
                cases += 1;
            }
        }
        mode_counts[mode] += 1;
    }
    std.debug.print("stream differential: {d} pattern sets (dfa {d}, nfa {d}, som {d}), {d} chunked scans, {d} reports, {d} DFA->NFA fallbacks\n", .{ mode_counts[0] + mode_counts[1] + mode_counts[2], mode_counts[0], mode_counts[1], mode_counts[2], cases, reports, dfa_fallbacks });
    for (mode_counts) |m| try testing.expect(m > 200);
    try testing.expect(dfa_fallbacks > 100);
    try testing.expect(cases > 15000);
    try testing.expect(reports > 10000);
}

test "stream: a block scan agrees with the PikeVM on which patterns match" {
    // The oracle itself, checked against an independent engine.
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xb10c);
    const r = prng.random();
    var bufs: [3]std.ArrayList(u8) = .{ .empty, .empty, .empty };
    defer for (&bufs) |*b| b.deinit(gpa);
    var hay_buf: [40]u8 = undefined;
    for (0..400) |_| {
        const npat = r.intRangeAtMost(usize, 1, 3);
        var pats: [3][]const u8 = undefined;
        for (0..npat) |i| {
            bufs[i].clearRetainingCapacity();
            try randomPattern(r, &bufs[i], gpa, 0);
            pats[i] = bufs[i].items;
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const hirs = try arena.allocator().alloc(zregx.syntax.Hir, npat);
        var bad = false;
        for (0..npat) |i| hirs[i] = zregx.syntax.parse(arena.allocator(), pats[i], .{}, null) catch {
            bad = true;
            break;
        };
        if (bad) continue;
        // utf8 = false: the PikeVM then reports empty matches inside a
        // codepoint too, like a stream.
        var nfa = try zregx.nfa.compile(gpa, hirs, .{ .utf8 = false });
        defer nfa.deinit();
        const vm: zregx.PikeVM = .{ .nfa = &nfa, .match_kind = .all };
        var vc = try vm.createCache(gpa);
        defer vc.deinit();
        const db = try stream.StreamDatabase.compileMany(gpa, pats[0..npat], .{});
        defer db.destroy();
        var scratch = try db.createScratch(gpa);
        defer scratch.deinit();
        for (0..5) |_| {
            const hay = randomHaystack(r, &hay_buf);
            var set = try zregx.PatternSet.init(gpa, npat);
            defer set.deinit(gpa);
            vm.whichOverlappingMatches(&vc, zregx.Input.init(hay), &set);
            var c: Collector = .{ .gpa = gpa };
            defer c.deinit();
            _ = try db.scan(&scratch, hay, &c, Collector.onMatch);
            var got: [3]bool = @splat(false);
            for (c.got.items) |g| got[g.pattern] = true;
            for (0..npat) |p| try testing.expectEqual(set.contains(@intCast(p)), got[p]);
            // Every end the oracle reports, the PikeVM confirms with an
            // anchored search of exactly that pattern up to that end.
            const want = try oracle(gpa, pats[0..npat], .{ .som_leftmost = true }, hay);
            defer gpa.free(want);
            for (want) |w| {
                var slots: [6]?usize = @splat(null);
                const in = zregx.Input.init(hay).withSpan(.{ .start = @intCast(w.start.?), .end = @intCast(w.end) }).withAnchored(.{ .pattern = w.pattern });
                try testing.expectEqual(@as(?u32, w.pattern), vm.searchSlots(&vc, in, slots[0 .. 2 * npat]));
                try testing.expectEqual(@as(?usize, @intCast(w.end)), slots[2 * w.pattern + 1]);
            }
        }
    }
}

const Log = struct {
    buf: [64]Report = undefined,
    len: usize = 0,
    fn on(l: *Log, m: stream.Match) stream.Action {
        l.buf[l.len] = .{ .end = m.end, .pattern = m.pattern, .start = m.start };
        l.len += 1;
        return .@"continue";
    }
    fn items(l: *const Log) []const Report {
        return l.buf[0..l.len];
    }
};

test "stream: word boundaries, anchors and UTF-8 across chunks" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |som| {
        const db = try stream.StreamDatabase.compileMany(gpa, &.{ "\\bfoo\\b", "^é", "bar$", "(?m)^x$", "\\Aab" }, .{ .som_leftmost = som });
        defer db.destroy();
        var scratch = try db.createScratch(gpa);
        defer scratch.deinit();
        const hay = "é foo\nx\nab foobar";
        // Every split point, including inside "é".
        for (0..hay.len + 1) |cut| {
            var s = db.openStream(gpa);
            defer s.deinit();
            var log: Log = .{};
            _ = try s.scan(&scratch, hay[0..cut], &log, Log.on);
            _ = try s.scan(&scratch, hay[cut..], &log, Log.on);
            _ = try s.finish(&scratch, &log, Log.on);
            const S = struct {
                fn r(end: u64, p: u32, start: u64, with: bool) Report {
                    return .{ .end = end, .pattern = p, .start = if (with) start else null };
                }
            };
            try expectReports(&.{
                S.r(2, 1, 0, som), S.r(6, 0, 3, som), S.r(8, 3, 7, som), S.r(18, 2, 15, som),
            }, log.items());
        }
    }
}

test "stream: the callback stops the stream" {
    const gpa = testing.allocator;
    const db = try stream.StreamDatabase.compile(gpa, "a", .{});
    defer db.destroy();
    var scratch = try db.createScratch(gpa);
    defer scratch.deinit();
    var s = db.openStream(gpa);
    defer s.deinit();
    var c: Collector = .{ .gpa = gpa, .limit = 2 };
    defer c.deinit();
    try testing.expectEqual(stream.Status.ok, try s.scan(&scratch, "xa", &c, Collector.onMatch));
    try testing.expectEqual(stream.Status.stopped, try s.scan(&scratch, "aaa", &c, Collector.onMatch));
    try testing.expectEqual(stream.Status.stopped, try s.scan(&scratch, "aaa", &c, Collector.onMatch));
    try testing.expectEqual(stream.Status.stopped, try s.finish(&scratch, &c, Collector.onMatch));
    try testing.expectEqual(@as(usize, 2), c.got.items.len);
    // Reset makes it usable again.
    s.reset();
    c.limit = 100;
    try testing.expectEqual(stream.Status.ok, try s.scan(&scratch, "aa", &c, Collector.onMatch));
    try testing.expectEqual(stream.Status.ok, try s.finish(&scratch, &c, Collector.onMatch));
    try testing.expectEqual(@as(usize, 4), c.got.items.len);
    try testing.expectEqual(@as(u64, 2), c.got.items[3].end);
}

test "stream: clone continues independently" {
    const gpa = testing.allocator;
    for ([_]stream.Options{ .{}, .{ .som_leftmost = true }, .{ .use_dfa = false } }) |opts| {
        const db = try stream.StreamDatabase.compile(gpa, "ab+c\\b", opts);
        defer db.destroy();
        var scratch = try db.createScratch(gpa);
        defer scratch.deinit();
        var s = db.openStream(gpa);
        defer s.deinit();
        var log: Log = .{};
        _ = try s.scan(&scratch, "xxabb", &log, Log.on);
        var t = try s.clone(gpa);
        defer t.deinit();
        _ = try s.scan(&scratch, "c", &log, Log.on);
        _ = try s.finish(&scratch, &log, Log.on);
        _ = try t.scan(&scratch, "bc d", &log, Log.on);
        _ = try t.finish(&scratch, &log, Log.on);
        const st: ?u64 = if (opts.som_leftmost) 2 else null;
        try expectReports(&.{ .{ .end = 6, .pattern = 0, .start = st }, .{ .end = 7, .pattern = 0, .start = st } }, log.items());
    }
}

test "stream: Unicode word boundary on non-ASCII switches the DFA to the NFA" {
    const gpa = testing.allocator;
    const db = try stream.StreamDatabase.compile(gpa, "\\bxy\\b", .{});
    defer db.destroy();
    var scratch = try db.createScratch(gpa);
    defer scratch.deinit();
    var s = db.openStream(gpa);
    defer s.deinit();
    var log: Log = .{};
    _ = try s.scan(&scratch, "xy xyé xy", &log, Log.on);
    try testing.expectEqual(.nfa, s.mode);
    _ = try s.scan(&scratch, "\u{3b2} xy", &log, Log.on);
    _ = try s.finish(&scratch, &log, Log.on);
    try expectReports(&.{ .{ .end = 2, .pattern = 0, .start = null }, .{ .end = 15, .pattern = 0, .start = null } }, log.items());
}

test "stream: a thrashing DFA cache gives up and the NFA takes over" {
    const gpa = testing.allocator;
    const pat = "[ab]*a[ab]{10}c";
    const db = try stream.StreamDatabase.compile(gpa, pat, .{ .dfa_cache_capacity = 1 });
    defer db.destroy();
    var scratch = try db.createScratch(gpa);
    defer scratch.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    const hay = try gpa.alloc(u8, 3000);
    defer gpa.free(hay);
    for (hay, 0..) |*b, i| b.* = if (i % 997 == 996) 'c' else if (prng.random().boolean()) 'a' else 'b';
    var c: Collector = .{ .gpa = gpa };
    defer c.deinit();
    var s = db.openStream(gpa);
    defer s.deinit();
    var i: usize = 0;
    while (i < hay.len) : (i += 512) _ = try s.scan(&scratch, hay[i..@min(hay.len, i + 512)], &c, Collector.onMatch);
    try testing.expectEqual(.nfa, s.mode);
    _ = try s.finish(&scratch, &c, Collector.onMatch);
    const want = try oracle(gpa, &.{pat}, .{}, hay);
    defer gpa.free(want);
    try expectReports(want, c.sorted());
}

test "stream: vectored scan reports offsets in the concatenation" {
    const gpa = testing.allocator;
    const db = try stream.StreamDatabase.compileMany(gpa, &.{ "foo", "o\\b", "\\z" }, .{});
    defer db.destroy();
    var scratch = try db.createScratch(gpa);
    defer scratch.deinit();
    var log: Log = .{};
    try testing.expectEqual(stream.Status.ok, try db.scanVector(&scratch, &.{ "f", "", "oo f", "o", "o" }, &log, Log.on));
    try expectReports(&.{
        .{ .end = 3, .pattern = 0, .start = null }, .{ .end = 3, .pattern = 1, .start = null },
        .{ .end = 7, .pattern = 0, .start = null }, .{ .end = 7, .pattern = 1, .start = null },
        .{ .end = 7, .pattern = 2, .start = null },
    }, log.items());
    // The scratch's stream is reused.
    log.len = 0;
    _ = try db.scan(&scratch, "foo", &log, Log.on);
    try testing.expectEqual(@as(usize, 3), log.len);
}

test "stream: scan a std.Io.Reader" {
    const gpa = testing.allocator;
    const db = try stream.StreamDatabase.compile(gpa, "needle\\d+", .{ .som_leftmost = true });
    defer db.destroy();
    var scratch = try db.createScratch(gpa);
    defer scratch.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..2000) |i| try text.print(gpa, "{s}", .{if (i % 100 == 7) "needle42 " else "hay "});

    // A small reader buffer, so the text arrives in many chunks; and an
    // unbuffered reader.
    for ([_]usize{ 7, 64, 0 }) |cap| {
        var src: std.Io.Reader = .fixed(text.items);
        var rbuf: [64]u8 = undefined;
        var lim = src.limited(.unlimited, rbuf[0..cap]);
        var s = db.openStream(gpa);
        defer s.deinit();
        var c: Collector = .{ .gpa = gpa };
        defer c.deinit();
        try testing.expectEqual(stream.Status.ok, try s.scanReader(&scratch, &lim.interface, &c, Collector.onMatch));
        _ = try s.finish(&scratch, &c, Collector.onMatch);
        try testing.expectEqual(@as(u64, text.items.len), s.bytesScanned());
        const want = try oracle(gpa, &.{"needle\\d+"}, .{ .som_leftmost = true }, text.items);
        defer gpa.free(want);
        try expectReports(want, c.sorted());
        // "needle4" and "needle42": every end is reported.
        try testing.expectEqual(@as(usize, 40), want.len);
    }
}

test "stream: memory per stream stays bounded" {
    const gpa = testing.allocator;
    const db = try stream.StreamDatabase.compileMany(gpa, &.{ "\\w+@\\w+\\.com", "(a|b)*c{3}", "\\bthe\\b" }, .{ .som_leftmost = true });
    defer db.destroy();
    var scratch = try db.createScratch(gpa);
    defer scratch.deinit();
    var s = db.openStream(gpa);
    defer s.deinit();
    var prng = std.Random.DefaultPrng.init(9);
    var chunk: [256]u8 = undefined;
    for (0..400) |_| {
        for (&chunk) |*b| b.* = "abc the@x.com \n"[prng.random().uintLessThan(usize, 15)];
        _ = try s.scan(&scratch, &chunk, {}, struct {
            fn f(_: void, _: stream.Match) stream.Action {
                return .@"continue";
            }
        }.f);
        const used = s.repr.capacity + s.raw.capacity * @sizeOf(@TypeOf(s.raw.items[0]));
        try testing.expect(used <= db.streamMemoryBound());
    }
}

test "stream: invalid patterns give a diagnostic" {
    var diag: stream.Diagnostic = .{};
    try testing.expectError(error.InvalidPattern, stream.StreamDatabase.compileMany(testing.allocator, &.{ "a", "(b" }, .{ .diagnostic = &diag }));
    try testing.expectEqual(@as(usize, 1), diag.pattern_index);
}

// ---- the Rust suite ------------------------------------------------------

/// Answers `is_match` and overlapping "which patterns" checks of the Rust
/// suite by streaming the haystack in small chunks. Bounded and anchored
/// searches and match spans are not stream questions: skipped.
fn StreamAdapter(comptime som: bool) type {
    return struct {
        pub const name = if (som) "stream-som" else "stream";
        db: *stream.StreamDatabase,
        scratch: stream.Scratch,
        all: bool,

        pub fn build(gpa: h.Allocator, t: *const h.Test, nfa: *const h.NFA) !?@This() {
            _ = nfa;
            const db = try stream.StreamDatabase.compileMany(gpa, t.regexes, .{
                .case_insensitive = t.case_insensitive,
                .unicode = t.unicode,
                .utf8 = t.utf8,
                .line_terminator = t.line_terminator,
                .som_leftmost = som,
            });
            errdefer db.destroy();
            return .{ .db = db, .scratch = try db.createScratch(gpa), .all = t.matchKind().? == .all };
        }
        pub fn deinit(self: *@This()) void {
            self.scratch.deinit();
            self.db.destroy();
        }

        const Any = struct {
            set: ?*h.PatternSet,
            first: ?u32 = null,
            fn on(a: *Any, m: stream.Match) stream.Action {
                if (a.first == null) a.first = m.pattern;
                const s = a.set orelse return .stop;
                s.insert(m.pattern);
                return .@"continue";
            }
        };

        fn run(self: *@This(), in: h.Input, a: *Any) error{Unsupported}!void {
            if (in.anchored.isAnchored() or in.start() != 0 or in.end() != in.haystack.len) return error.Unsupported;
            var s = self.db.openStream(testing.allocator);
            defer s.deinit();
            // Chunks of 1, 2, 3, ... bytes.
            var i: usize = 0;
            var n: usize = 1;
            while (i < in.haystack.len) : (n += 1) {
                const end = @min(in.haystack.len, i + n);
                if ((s.scan(&self.scratch, in.haystack[i..end], a, Any.on) catch return error.Unsupported) == .stopped) return;
                i = end;
            }
            _ = s.finish(&self.scratch, a, Any.on) catch return error.Unsupported;
        }

        pub fn search(self: *@This(), in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
            if (slots.len != 0 or !in.earliest) return error.Unsupported;
            var a: Any = .{ .set = null };
            try self.run(in, &a);
            return a.first;
        }

        pub fn which(self: *@This(), in: h.Input, set: *h.PatternSet) error{Unsupported}!void {
            // Leftmost-first overlapping searches let earlier patterns
            // shadow later ones; streams report every match.
            if (!self.all) return error.Unsupported;
            var a: Any = .{ .set = set };
            try self.run(in, &a);
        }
    };
}

test "suite: stream" {
    try h.runSuite(StreamAdapter(false));
}

test "suite: stream with start of match" {
    try h.runSuite(StreamAdapter(true));
}
