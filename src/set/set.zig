//! `RegexSet`: match many patterns against one haystack in a single scan
//! and report which of them match.
//!
//! This answers "which of these N rules apply to this input?", the way
//! Rust's `RegexSet` and a Hyperscan block-mode database do. The cost of a
//! scan grows with the size of all patterns together, not with N times the
//! haystack.
//!
//! A set reports *which* patterns match, not where. To get match positions
//! for the patterns that matched, compile those patterns as `Regex` values.

const std = @import("std");
const core = @import("../core.zig");
const regex = @import("../regex.zig");

const Allocator = std.mem.Allocator;
pub const PatternSet = core.PatternSet;

pub const RegexSet = struct {
    re: regex.Regex,

    /// Compile `patterns` into one set. Pattern `i` has ID `i`. The
    /// `match_kind` in `opts` is ignored: a set always looks for every
    /// pattern. A syntax error fills `opts.diagnostic`, including the index
    /// of the bad pattern.
    pub fn compile(gpa: Allocator, patterns: []const []const u8, opts: regex.Options) regex.CompileError!RegexSet {
        var o = opts;
        o.match_kind = .all;
        return .{ .re = try regex.Regex.compileMany(gpa, patterns, o) };
    }

    pub fn deinit(self: *RegexSet) void {
        self.re.deinit();
    }

    pub fn createCache(self: *const RegexSet, gpa: Allocator) Allocator.Error!regex.Cache {
        return self.re.createCache(gpa);
    }

    /// An empty `PatternSet` with room for every pattern of this set.
    pub fn createPatternSet(self: *const RegexSet, gpa: Allocator) Allocator.Error!PatternSet {
        return PatternSet.init(gpa, self.patternLen());
    }

    pub fn patternLen(self: *const RegexSet) usize {
        return self.re.patternLen();
    }

    /// Whether any pattern matches. Stops at the first match found.
    pub fn isMatch(self: *const RegexSet, cache: *regex.Cache, haystack: []const u8) bool {
        return self.re.isMatch(cache, haystack);
    }

    /// Clear `set`, then add every pattern that matches anywhere in
    /// `haystack`. The scan stops early once every pattern has matched.
    pub fn matches(self: *const RegexSet, cache: *regex.Cache, haystack: []const u8, set: *PatternSet) void {
        self.matchesInput(cache, core.Input.init(haystack), set);
    }

    /// Like `matches`, for a sub-span or an anchored search. Set
    /// `input.earliest` to stop after the first match found.
    pub fn matchesInput(self: *const RegexSet, cache: *regex.Cache, input: core.Input, set: *PatternSet) void {
        set.clear();
        self.re.whichMatches(cache, input, set);
    }
};

const testing = std.testing;

test "regex set reports every matching pattern" {
    const gpa = testing.allocator;
    // The example from Rust's RegexSet docs.
    var set = try RegexSet.compile(gpa, &.{
        "\\w+",
        "\\d+",
        "\\pL+",
        "foo",
        "bar",
        "barfoo",
        "foobar",
    }, .{});
    defer set.deinit();
    var cache = try set.createCache(gpa);
    defer cache.deinit();
    var found = try set.createPatternSet(gpa);
    defer found.deinit(gpa);

    set.matches(&cache, "foobar", &found);
    const want = [_]bool{ true, false, true, true, true, false, true };
    for (want, 0..) |w, i| try testing.expectEqual(w, found.contains(@intCast(i)));
    try testing.expectEqual(@as(usize, 5), found.count);

    // Results from an earlier scan are cleared.
    set.matches(&cache, "123", &found);
    try testing.expect(found.contains(0) and found.contains(1));
    try testing.expectEqual(@as(usize, 2), found.count);

    try testing.expect(set.isMatch(&cache, "!bar!"));
    try testing.expect(!set.isMatch(&cache, "!!!"));
}

test "regex set anchored and overlapping patterns" {
    const gpa = testing.allocator;
    var set = try RegexSet.compile(gpa, &.{ "^a", "a$", "^a$", "b" }, .{});
    defer set.deinit();
    var cache = try set.createCache(gpa);
    defer cache.deinit();
    var found = try set.createPatternSet(gpa);
    defer found.deinit(gpa);

    set.matches(&cache, "a", &found);
    try testing.expectEqual(@as(usize, 3), found.count);
    try testing.expect(!found.contains(3));

    set.matches(&cache, "ab", &found);
    try testing.expect(found.contains(0) and found.contains(3));
    try testing.expectEqual(@as(usize, 2), found.count);

    // Only part of the haystack: "b" alone.
    set.matchesInput(&cache, core.Input.init("ab").withSpan(.{ .start = 1, .end = 2 }), &found);
    try testing.expect(found.contains(3));
    try testing.expectEqual(@as(usize, 1), found.count);
}

test "regex set compile error names the pattern" {
    const gpa = testing.allocator;
    var diag: regex.Diagnostic = .{};
    try testing.expectError(error.InvalidPattern, RegexSet.compile(gpa, &.{ "ok", "(bad" }, .{ .diagnostic = &diag }));
    try testing.expectEqual(@as(usize, 1), diag.pattern_index);
}
