//! `RegexSet`: match many patterns against one haystack in a single scan
//! and report which of them match.
//!
//! This answers "which of these N rules apply to this input?", the way
//! Rust's `RegexSet` and a Hyperscan block-mode database do. The cost of a
//! scan grows with the size of all patterns together, not with N times the
//! haystack.
//!
//! Beyond "which", a set can also say where, without compiling each
//! pattern on its own (what Rust users do):
//! - `overlappingEnds` / `scan`: every match end of every pattern, in one
//!   pass, optionally with each match's leftmost start (Hyperscan style;
//!   `scan` reports through a callback that can stop the scan);
//! - `findEachPattern` / `capturesPattern`: each pattern's own
//!   leftmost-first match (and groups), found by one reverse scan for
//!   every pattern's leftmost start plus a search anchored to the pattern.

const std = @import("std");
const core = @import("../core.zig");
const regex = @import("../regex.zig");

const Allocator = std.mem.Allocator;
pub const PatternSet = core.PatternSet;

/// Many patterns compiled into one automaton. `matches` reports which
/// patterns match in one scan; `scan` and `overlappingEnds` report where.
/// Always uses `MatchKind.all`. Immutable and shareable like `Regex`.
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

    /// Free the set.
    pub fn deinit(self: *RegexSet) void {
        self.re.deinit();
    }

    /// Make the scratch memory searches need. One cache per thread.
    pub fn createCache(self: *const RegexSet, gpa: Allocator) Allocator.Error!regex.Cache {
        return self.re.createCache(gpa);
    }

    /// An empty `PatternSet` with room for every pattern of this set.
    pub fn createPatternSet(self: *const RegexSet, gpa: Allocator) Allocator.Error!PatternSet {
        return PatternSet.init(gpa, self.patternLen());
    }

    /// How many patterns the set holds.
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

    /// Every match end of every pattern, left to right (Hyperscan's block
    /// mode). See `Regex.overlappingEnds`.
    pub fn overlappingEnds(self: *const RegexSet, cache: *regex.Cache, input: core.Input) regex.OverlappingEndIter {
        return self.re.overlappingEnds(cache, input);
    }

    /// Every overlapping match span of every pattern. Quadratic in the
    /// worst case. See `Regex.overlappingIter`.
    pub fn overlappingIter(self: *const RegexSet, cache: *regex.Cache, input: core.Input) regex.OverlappingIter {
        return self.re.overlappingIter(cache, input);
    }

    /// Report every match end of every pattern to `callback` until it
    /// returns `.stop`; true if it did. See `Regex.scan`.
    pub fn scan(self: *const RegexSet, cache: *regex.Cache, input: core.Input, start_mode: regex.StartMode, context: anytype, comptime callback: fn (@TypeOf(context), regex.ScanMatch) regex.ScanAction) bool {
        return self.re.scan(cache, input, start_mode, context, callback);
    }

    /// For each pattern, its leftmost-first match as if it had been
    /// compiled as a `Regex` on its own (null if it does not match), in
    /// one reverse scan plus one anchored search per matching pattern.
    /// `out.len` must be at least `patternLen()`.
    pub fn findEachPattern(self: *const RegexSet, cache: *regex.Cache, input: core.Input, out: []?core.Match) void {
        self.re.findEachPattern(cache, input, out);
    }

    /// The leftmost-first match of pattern `pid` alone, or null.
    pub fn findPattern(self: *const RegexSet, cache: *regex.Cache, input: core.Input, pid: core.PatternID) ?core.Match {
        return self.re.findPattern(cache, input, pid);
    }

    /// An empty `Captures` sized for every pattern of this set.
    pub fn createCaptures(self: *const RegexSet, gpa: Allocator) Allocator.Error!regex.Captures {
        return self.re.createCaptures(gpa);
    }

    /// The leftmost-first match of pattern `pid` alone and its groups.
    /// Returns false (and clears `caps`) if it does not match.
    pub fn capturesPattern(self: *const RegexSet, cache: *regex.Cache, input: core.Input, pid: core.PatternID, caps: *regex.Captures) bool {
        return self.re.capturesPattern(cache, input, pid, caps);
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
