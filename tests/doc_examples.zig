//! The code samples of README.md and docs/*.md, compiled and run.
//!
//! Each test holds one sample as it appears in the docs (between the
//! `// ---` markers), plus the checks that back up what the prose says
//! about its output. When you change a sample in the docs, change it here
//! too.

const std = @import("std");
const zregx = @import("zregx");

const testing = std.testing;

test "docs: overlapping match ends" {
    const gpa = testing.allocator;
    // ---
    var re = try zregx.Regex.compileMany(gpa, &.{ "foo", "oo", "f(o+)" }, .{ .match_kind = .all });
    defer re.deinit();
    var cache = try re.createCache(gpa);
    defer cache.deinit();

    var it = re.overlappingEnds(&cache, zregx.Input.init("foo"));
    while (it.next()) |hm| {
        const start = it.start(hm); // optional: costs a reverse scan
        std.debug.print("pattern {d}: [{d}, {d})\n", .{ hm.pattern, start, hm.offset });
    }
    // pattern 2: [0, 2)   pattern 0: [0, 3)   pattern 2: [0, 3)   pattern 1: [1, 3)
    // ---
    var it2 = re.overlappingEnds(&cache, zregx.Input.init("foo"));
    const want = [_]struct { u32, usize, usize }{ .{ 2, 0, 2 }, .{ 0, 0, 3 }, .{ 2, 0, 3 }, .{ 1, 1, 3 } };
    for (want) |w| {
        const hm = it2.next().?;
        try testing.expectEqual(w[0], hm.pattern);
        try testing.expectEqual(w[1], it2.start(hm));
        try testing.expectEqual(w[2], hm.offset);
    }
    try testing.expectEqual(@as(?zregx.HalfMatch, null), it2.next());
}

test "docs: callback scan with early stop" {
    const gpa = testing.allocator;
    // ---
    var set = try zregx.RegexSet.compile(gpa, &.{ "error", "warn(ing)?", "\\d{3}" }, .{});
    defer set.deinit();
    var cache = try set.createCache(gpa);
    defer cache.deinit();

    const Counter = struct {
        hits: [3]usize = .{ 0, 0, 0 },
        fn onMatch(self: *@This(), m: zregx.ScanMatch) zregx.ScanAction {
            self.hits[m.pattern] += 1;
            // Stop the whole scan at the first error.
            return if (m.pattern == 0) .stop else .@"continue";
        }
    };
    var c: Counter = .{};
    const stopped = set.scan(&cache, zregx.Input.init("warn 404, warning 500, error 503"), .none, &c, Counter.onMatch);
    // stopped == true; c.hits == .{ 1, 3, 2 }
    // ---
    try testing.expect(stopped);
    // `warn(ing)?` ends after "warn" twice ("warn", "warn" of "warning")
    // and after "warning" once.
    try testing.expectEqual([3]usize{ 1, 3, 2 }, c.hits);
}

test "docs: per-pattern matches" {
    const gpa = testing.allocator;
    // ---
    var re = try zregx.Regex.compileMany(gpa, &.{ "\\w+", "\\d+", "x(\\d)" }, .{});
    defer re.deinit();
    var cache = try re.createCache(gpa);
    defer cache.deinit();

    const in = zregx.Input.init("ab x12 cd");
    var out: [3]?zregx.Match = undefined;
    re.findEachPattern(&cache, in, &out);
    // out[0] = [0, 2) "ab"   out[1] = [4, 6) "12"   out[2] = [3, 5) "x1"
    // A plain `re.find` reports only [0, 2): pattern 0 wins there.

    var caps = try re.createCaptures(gpa);
    defer caps.deinit();
    _ = re.capturesPattern(&cache, in, 2, &caps); // caps.get(1) = [4, 5) "1"
    // ---
    try testing.expectEqual(zregx.Span{ .start = 0, .end = 2 }, out[0].?.span);
    try testing.expectEqual(zregx.Span{ .start = 4, .end = 6 }, out[1].?.span);
    try testing.expectEqual(zregx.Span{ .start = 3, .end = 5 }, out[2].?.span);
    try testing.expectEqual(zregx.Span{ .start = 0, .end = 2 }, re.find(&cache, "ab x12 cd").?.span);
    try testing.expectEqual(zregx.Span{ .start = 4, .end = 5 }, caps.get(1).?);
}

test "docs: full DFA, serialized and loaded" {
    const gpa = testing.allocator;
    const dfa = zregx.engine.dfa;
    // ---
    var re = try dfa.buildDense(gpa, &.{"[a-z]+ing"}, .{ .dfa = .{ .minimize = true } });
    defer re.deinit();
    const m = (try re.find("singing in the rain")).?; // [0, 7)

    // Save the tables; load them later without copying or allocating.
    const bytes = try re.toBytes(gpa);
    defer gpa.free(bytes);
    const loaded = try dfa.denseFromBytes(bytes); // borrows `bytes`
    const m2 = (try loaded.find("singing in the rain")).?; // same match
    // ---
    try testing.expectEqual(zregx.Span{ .start = 0, .end = 7 }, m.span);
    try testing.expectEqual(m, m2);
    // Searches can quit on a Unicode word boundary next to non-ASCII.
    var wb = try dfa.buildDense(gpa, &.{"\\bé"}, .{});
    defer wb.deinit();
    try testing.expectError(error.Quit, wb.find("x é"));
}

test "docs: streaming" {
    const gpa = testing.allocator;
    const stream = zregx.stream;
    // ---
    const db = try zregx.StreamDatabase.compileMany(gpa, &.{ "hello", "wor\\w+" }, .{ .som_leftmost = true });
    defer db.destroy();
    var scratch = try db.createScratch(gpa); // one per thread
    defer scratch.deinit();

    const Print = struct {
        fn onMatch(_: void, m: stream.Match) stream.Action {
            std.debug.print("pattern {d}: [{?d}, {d})\n", .{ m.pattern, m.start, m.end });
            return .@"continue";
        }
    };
    var s = db.openStream(gpa); // one per logical input; small
    defer s.deinit();
    _ = try s.scan(&scratch, "hel", {}, Print.onMatch);
    _ = try s.scan(&scratch, "lo wo", {}, Print.onMatch); // pattern 0: [0, 5)
    _ = try s.scan(&scratch, "rld", {}, Print.onMatch); // pattern 1: [6, 10), [6, 11)
    _ = try s.finish(&scratch, {}, Print.onMatch);
    // ---
    const Collect = struct {
        got: std.ArrayList(stream.Match) = .empty,
        fn onMatch(self: *@This(), m: stream.Match) stream.Action {
            self.got.append(testing.allocator, m) catch return .stop;
            return .@"continue";
        }
    };
    var col: Collect = .{};
    defer col.got.deinit(gpa);
    // Vectored mode gives the same reports for the same bytes.
    _ = try db.scanVector(&scratch, &.{ "hel", "lo wo", "rld" }, &col, Collect.onMatch);
    const want = [_]stream.Match{
        .{ .pattern = 0, .start = 0, .end = 5 },
        .{ .pattern = 1, .start = 6, .end = 10 },
        .{ .pattern = 1, .start = 6, .end = 11 },
    };
    try testing.expectEqualSlices(stream.Match, &want, col.got.items);
}

test "docs: stream from a std.Io.Reader" {
    const gpa = testing.allocator;
    const stream = zregx.stream;
    const db = try zregx.StreamDatabase.compile(gpa, "\\bERROR\\b", .{});
    defer db.destroy();
    var scratch = try db.createScratch(gpa);
    defer scratch.deinit();
    // ---
    var reader: std.Io.Reader = .fixed("ok\nERROR disk\nok\nERROR net\n");
    const Count = struct {
        n: usize = 0,
        fn onMatch(self: *@This(), _: stream.Match) stream.Action {
            self.n += 1;
            return .@"continue";
        }
    };
    var count: Count = .{};
    var s = db.openStream(gpa);
    defer s.deinit();
    _ = try s.scanReader(&scratch, &reader, &count, Count.onMatch);
    _ = try s.finish(&scratch, &count, Count.onMatch);
    // count.n == 2
    // ---
    try testing.expectEqual(@as(usize, 2), count.n);
}

/// One row of the examples in docs/syntax.md.
const SyntaxCase = struct { pattern: []const u8, hay: []const u8, want: ?[2]usize, opts: zregx.Options = .{}, bad: bool = false };

test "docs: syntax reference examples" {
    const gpa = testing.allocator;
    const cases = [_]SyntaxCase{
        // Characters and escapes.
        .{ .pattern = "a.c", .hay = "a\nc abc", .want = .{ 4, 7 } },
        .{ .pattern = "(?s)a.c", .hay = "a\nc", .want = .{ 0, 3 } },
        .{ .pattern = "\\x41\\x{263A}\\u{1F600}", .hay = "A☺😀", .want = .{ 0, 8 } },
        .{ .pattern = "\\t\\n", .hay = "x\t\n", .want = .{ 1, 3 } },
        .{ .pattern = "\\.\\*\\?", .hay = "a.*?", .want = .{ 1, 4 } },
        // Classes.
        .{ .pattern = "[^0-9]+", .hay = "12ab3", .want = .{ 2, 4 } },
        .{ .pattern = "[[:alpha:]]+", .hay = "12ab3", .want = .{ 2, 4 } },
        .{ .pattern = "[a-z&&[^aeiou]]+", .hay = "aeibcd", .want = .{ 3, 6 } },
        .{ .pattern = "[\\w--\\d]+", .hay = "12ab3", .want = .{ 2, 4 } },
        .{ .pattern = "[a-g~~c-k]+", .hay = "dab", .want = .{ 1, 3 } },
        .{ .pattern = "\\d+", .hay = "x٣4", .want = .{ 1, 4 } },
        .{ .pattern = "(?-u:\\d)+", .hay = "x٣4", .want = .{ 3, 4 } },
        .{ .pattern = "\\pL+", .hay = "1αβ2", .want = .{ 1, 5 } },
        .{ .pattern = "\\p{Greek}+", .hay = "aαβ", .want = .{ 1, 5 } },
        .{ .pattern = "\\p{sc=Greek}", .hay = "aα", .want = .{ 1, 3 } },
        .{ .pattern = "\\p{scx=Grek}", .hay = "aα", .want = .{ 1, 3 } },
        .{ .pattern = "\\p{gc=Lu}+", .hay = "aBC", .want = .{ 1, 3 } },
        .{ .pattern = "\\P{L}+", .hay = "ab12", .want = .{ 2, 4 } },
        .{ .pattern = "\\p{Age=1.1}", .hay = "😀a", .want = .{ 4, 5 } },
        .{ .pattern = "\\p{WB=ALetter}+", .hay = "1ab", .want = .{ 1, 3 } },
        .{ .pattern = "\\p{Emoji_Presentation}", .hay = "a😀", .want = .{ 1, 5 } },
        .{ .pattern = "[\\pL--\\p{Greek}&&\\p{Lu}]+", .hay = "aΩBC", .want = .{ 3, 5 } },
        .{ .pattern = "\\p{sc!=Greek}+", .hay = "αab", .want = .{ 2, 4 } },
        .{ .pattern = "\\p{script=greek}", .hay = "aα", .want = .{ 1, 3 } },
        .{ .pattern = "\\p{Any}", .hay = "😀", .want = .{ 0, 4 } },
        .{ .pattern = ".", .hay = "\xff", .want = null },
        .{ .pattern = "\\y", .hay = "", .want = null, .bad = true },
        // Repetition.
        .{ .pattern = "a{2,3}", .hay = "aaaa", .want = .{ 0, 3 } },
        .{ .pattern = "a{2,3}?", .hay = "aaaa", .want = .{ 0, 2 } },
        .{ .pattern = "a{2,}", .hay = "aaaa", .want = .{ 0, 4 } },
        .{ .pattern = "(?U)a+", .hay = "aaa", .want = .{ 0, 1 } },
        // Alternation is leftmost-first.
        .{ .pattern = "sam|samwise", .hay = "samwise", .want = .{ 0, 3 } },
        // Anchors and boundaries.
        .{ .pattern = "^b", .hay = "a\nb", .want = null },
        .{ .pattern = "(?m)^b", .hay = "a\nb", .want = .{ 2, 3 } },
        .{ .pattern = "(?m)\\Ab", .hay = "a\nb", .want = null },
        .{ .pattern = "a$", .hay = "a\n", .want = null },
        .{ .pattern = "(?m)a$", .hay = "a\n", .want = .{ 0, 1 } },
        .{ .pattern = "(?Rm)a$", .hay = "a\r\n", .want = .{ 0, 1 } },
        .{ .pattern = "\\bcat\\b", .hay = "concat cat", .want = .{ 7, 10 } },
        .{ .pattern = "\\Bcat", .hay = "cat concat", .want = .{ 7, 10 } },
        .{ .pattern = "\\b{start}\\w+", .hay = "  hi", .want = .{ 2, 4 } },
        .{ .pattern = "\\<\\w+\\>", .hay = "  hi", .want = .{ 2, 4 } },
        .{ .pattern = "\\w+\\b{end}", .hay = "hi  ", .want = .{ 0, 2 } },
        .{ .pattern = "\\b{start-half}x", .hay = "ax x", .want = .{ 3, 4 } },
        .{ .pattern = "\\bé", .hay = "café é", .want = .{ 6, 8 } },
        .{ .pattern = "(?-u:\\b)é", .hay = "café", .want = .{ 3, 5 } },
        // Groups and flags.
        .{ .pattern = "(?P<_a.b[0]>x)", .hay = "x", .want = .{ 0, 1 } },
        .{ .pattern = "(?P<1a>x)", .hay = "", .want = null, .bad = true },
        .{ .pattern = "(?<a>x)(?<a>y)", .hay = "", .want = null, .bad = true },
        .{ .pattern = "(?i)straße", .hay = "STRASSE STRAẞE", .want = .{ 8, 16 } },
        .{ .pattern = "(?i)k", .hay = "\u{212A}", .want = .{ 0, 3 } },
        .{ .pattern = "(?i:a)b", .hay = "AB Ab", .want = .{ 3, 5 } },
        .{ .pattern = "(?x) a \\  b # comment", .hay = "a b", .want = .{ 0, 3 } },
        .{ .pattern = "(?-u:\\xFF)", .hay = "a\xff", .want = .{ 1, 2 }, .opts = .{ .utf8 = false } },
    };
    for (cases) |c| {
        if (c.bad) {
            if (zregx.Regex.compile(gpa, c.pattern, c.opts)) |ok| {
                var re = ok;
                re.deinit();
                std.debug.print("syntax example {s} should not compile\n", .{c.pattern});
                return error.TestUnexpectedResult;
            } else |e| try testing.expectEqual(error.InvalidPattern, e);
            continue;
        }
        var re = zregx.Regex.compile(gpa, c.pattern, c.opts) catch |e| {
            std.debug.print("compile failed: {s}: {s}\n", .{ c.pattern, @errorName(e) });
            return e;
        };
        defer re.deinit();
        var cache = try re.createCache(gpa);
        defer cache.deinit();
        const got: ?[2]usize = if (re.find(&cache, c.hay)) |m| .{ m.start(), m.end() } else null;
        if (!std.meta.eql(got, c.want)) {
            std.debug.print("syntax example {s} on {f}: got {any}, want {any}\n", .{ c.pattern, std.zig.fmtString(c.hay), got, c.want });
            return error.TestUnexpectedResult;
        }
    }
    // Things the syntax rejects, with the diagnostic the guide quotes.
    const bad = [_]struct { []const u8, zregx.syntax.ErrorKind }{
        .{ "(a)\\1", .unsupported_backreference },
        .{ "a(?=b)", .unsupported_look_around },
        .{ "(?<=a)b", .unsupported_look_around },
        .{ "\\p{Klingon}", .unicode_property_not_found },
        .{ "\\p{sc=Klingon}", .unicode_property_value_not_found },
    };
    for (bad) |b| {
        var diag: zregx.Diagnostic = .{};
        try testing.expectError(error.InvalidPattern, zregx.Regex.compile(gpa, b[0], .{ .diagnostic = &diag }));
        try testing.expectEqual(b[1], diag.kind);
    }
}
