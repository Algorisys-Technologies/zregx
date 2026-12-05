//! Types shared by every engine.

const std = @import("std");

/// Identifies one pattern when several are compiled together. The first
/// pattern is 0.
pub const PatternID = u32;
/// Index of a state in an automaton.
pub const StateID = u32;

/// A half-open byte range [start, end) in a haystack.
pub const Span = struct {
    start: usize,
    end: usize,

    /// Number of bytes in the span.
    pub fn len(self: Span) usize {
        return self.end - self.start;
    }
    /// Whether the span holds no bytes (an empty match).
    pub fn isEmpty(self: Span) bool {
        return self.start == self.end;
    }
};

/// A match: which pattern and where.
pub const Match = struct {
    pattern: PatternID,
    span: Span,

    /// Offset of the first byte of the match.
    pub fn start(self: Match) usize {
        return self.span.start;
    }
    /// Offset just past the last byte of the match.
    pub fn end(self: Match) usize {
        return self.span.end;
    }
    /// Whether the match is empty.
    pub fn isEmpty(self: Match) bool {
        return self.span.isEmpty();
    }
};

/// Only one end of a match is known, as from a forward DFA scan.
pub const HalfMatch = struct {
    pattern: PatternID,
    offset: usize,
};

/// How to choose among several possible matches.
pub const MatchKind = enum {
    /// Prefer the alternative written first, like Perl and Rust `regex`.
    leftmost_first,
    /// Report every match. Used for overlapping and multi-pattern scans,
    /// where "which patterns match anywhere" is the question.
    all,
};

/// Where a search may start a match.
pub const Anchored = union(enum) {
    /// Matches may start anywhere in the search span.
    no,
    /// Matches must start at the beginning of the search span.
    yes,
    /// Like `yes`, but only for one pattern.
    pattern: PatternID,

    /// Whether matches must start at the beginning of the span.
    pub fn isAnchored(self: Anchored) bool {
        return self != .no;
    }
};

/// The parameters of one search. The haystack is the whole text, so
/// assertions like `\b` can look outside `span`.
pub const Input = struct {
    haystack: []const u8,
    span: Span,
    anchored: Anchored = .no,
    /// Stop at the first match end seen, even if a longer match exists.
    earliest: bool = false,

    /// Search all of `haystack`, unanchored.
    pub fn init(haystack: []const u8) Input {
        return .{ .haystack = haystack, .span = .{ .start = 0, .end = haystack.len } };
    }

    /// Start of the search span.
    pub fn start(self: Input) usize {
        return self.span.start;
    }
    /// End of the search span.
    pub fn end(self: Input) usize {
        return self.span.end;
    }

    /// A copy that searches only `s`. Assertions still see the whole haystack.
    pub fn withSpan(self: Input, s: Span) Input {
        var out = self;
        out.span = s;
        return out;
    }
    /// A copy with anchoring `a`.
    pub fn withAnchored(self: Input, a: Anchored) Input {
        var out = self;
        out.anchored = a;
        return out;
    }
    /// A copy with `earliest` set to `e`.
    pub fn withEarliest(self: Input, e: bool) Input {
        var out = self;
        out.earliest = e;
        return out;
    }

    /// The search span is invalid or empty in a way that rules out any match.
    pub fn isDone(self: Input) bool {
        return self.span.start > self.span.end;
    }

    /// Whether `offset` is not inside a UTF-8 sequence. Empty matches in
    /// UTF-8 mode are only reported at such offsets.
    pub fn isCharBoundary(self: Input, offset: usize) bool {
        return @import("util/utf8.zig").isBoundary(self.haystack, offset);
    }
};

/// A set of pattern IDs, for "which patterns matched" queries.
pub const PatternSet = struct {
    bits: std.DynamicBitSetUnmanaged = .{},
    count: usize = 0,

    /// A set for pattern IDs `0..capacity`. Free with `deinit`.
    pub fn init(gpa: std.mem.Allocator, capacity: usize) !PatternSet {
        return .{ .bits = try std.DynamicBitSetUnmanaged.initEmpty(gpa, capacity) };
    }
    /// Free the set's memory.
    pub fn deinit(self: *PatternSet, gpa: std.mem.Allocator) void {
        self.bits.deinit(gpa);
    }
    /// Add pattern `pid`. Adding it twice has no effect.
    pub fn insert(self: *PatternSet, pid: PatternID) void {
        if (!self.bits.isSet(pid)) {
            self.bits.set(pid);
            self.count += 1;
        }
    }
    /// Whether pattern `pid` is in the set.
    pub fn contains(self: *const PatternSet, pid: PatternID) bool {
        return self.bits.isSet(pid);
    }
    /// Whether the set holds no patterns.
    pub fn isEmpty(self: *const PatternSet) bool {
        return self.count == 0;
    }
    /// Whether the set holds every pattern, so a scan can stop early.
    pub fn isFull(self: *const PatternSet) bool {
        return self.count == self.bits.bit_length;
    }
    /// Remove every pattern, keeping the memory.
    pub fn clear(self: *PatternSet) void {
        self.bits.unsetAll();
        self.count = 0;
    }
};
