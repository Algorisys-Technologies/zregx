//! Regexes compiled by a build step (build.zig: `comptime_test_regexes`)
//! and loaded at comptime with `comptimeRegex`. They must agree with the
//! same patterns compiled at run time.

const std = @import("std");
const zregx = @import("zregx");
const dfa = zregx.engine.dfa;
const testing = std.testing;

const ing = dfa.comptimeRegex(@embedFile("ing.dfa"));
const date = dfa.comptimeRegex(@embedFile("date.dfa"));
const multi = dfa.comptimeRegex(@embedFile("multi.dfa"));
const holmes = dfa.comptimeRegex(@embedFile("holmes.dfa"));
const words = dfa.comptimeRegex(@embedFile("words.dfa"));

test "comptime regex finds matches without allocating" {
    const m = (try ing.find("we are singing loudly")).?;
    try testing.expectEqual(zregx.Span{ .start = 7, .end = 14 }, m.span);
    try testing.expect(try date.isMatch("on 2024-05-17."));
    try testing.expect(!try date.isMatch("on 2024-5-17."));
    try testing.expectEqual(zregx.Span{ .start = 3, .end = 13 }, (try date.find("on 2024-05-17.")).?.span);
    const hm = (try holmes.find("Mr. HOLMES and sherLOCK")).?;
    try testing.expectEqual(zregx.Span{ .start = 4, .end = 10 }, hm.span);
    // Unicode \b next to a non-ASCII byte: the DFA can't decide.
    try testing.expectError(error.Quit, multi.find("\u{e9}quux"));
}

test "comptime regex searches at comptime too" {
    comptime {
        @setEvalBranchQuota(100_000);
        const m = (ing.find("bring it") catch unreachable).?;
        std.debug.assert(m.span.start == 0 and m.span.end == 5);
    }
}

test "comptime regex agrees with runtime-compiled DFAs" {
    const gpa = testing.allocator;
    const Case = struct { patterns: []const []const u8, opts: dfa.regex.Options };
    const cases = [_]Case{
        .{ .patterns = &.{"[a-z]+ing"}, .opts = .{} },
        .{ .patterns = &.{"\\d{4}-\\d{2}-\\d{2}"}, .opts = .{} },
        .{ .patterns = &.{ "foo[0-9]+", "[a-z]+bar", "\\bqu+x\\b" }, .opts = .{} },
        .{ .patterns = &.{"sherlock|holmes"}, .opts = .{ .syntax = .{ .case_insensitive = true } } },
        .{ .patterns = &.{"\\w+\\s+jumps"}, .opts = .{} },
    };
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    const pieces = [_][]const u8{ "foo1", "bar", "zbar", "quux", " ", "ing", "sing", "2024-05-17", "-", "Holmes", "SHERLOCK", "jumps", "fox", "\n", "9", "qu" };
    var hay: std.ArrayList(u8) = .empty;
    defer hay.deinit(gpa);
    inline for (.{ ing, date, multi, holmes, words }, 0..) |ct, ci| {
        var re = try dfa.buildDense(gpa, cases[ci].patterns, cases[ci].opts);
        defer re.deinit();
        for (0..300) |_| {
            hay.clearRetainingCapacity();
            for (0..r.uintAtMost(usize, 12)) |_| try hay.appendSlice(gpa, pieces[r.uintLessThan(usize, pieces.len)]);
            var a = ct.findIter(hay.items);
            var b = re.findIter(hay.items);
            while (true) {
                const x = try a.next();
                const y = try b.next();
                try testing.expectEqual(y, x);
                if (x == null) break;
            }
        }
    }
}
