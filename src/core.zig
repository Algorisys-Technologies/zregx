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

    pub fn len(self: Span) usize {
        return self.end - self.start;
    }
    pub fn isEmpty(self: Span) bool {
        return self.start == self.end;
    }
};

/// A match: which pattern and where.
pub const Match = struct {
    pattern: PatternID,
    span: Span,

    pub fn start(self: Match) usize {
        return self.span.start;
    }
    pub fn end(self: Match) usize {
        return self.span.end;
    }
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

pub const Anchored = union(enum) {
    /// Matches may start anywhere in the search span.
    no,
    /// Matches must start at the beginning of the search span.
    yes,
    /// Like `yes`, but only for one pattern.
    pattern: PatternID,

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

    pub fn init(haystack: []const u8) Input {
        return .{ .haystack = haystack, .span = .{ .start = 0, .end = haystack.len } };
    }

    pub fn start(self: Input) usize {
        return self.span.start;
    }
    pub fn end(self: Input) usize {
        return self.span.end;
    }

    pub fn withSpan(self: Input, s: Span) Input {
        var out = self;
        out.span = s;
        return out;
    }
    pub fn withAnchored(self: Input, a: Anchored) Input {
        var out = self;
        out.anchored = a;
        return out;
    }
    pub fn withEarliest(self: Input, e: bool) Input {
        var out = self;
        out.earliest = e;
        return out;
    }

    /// The search span is invalid or empty in a way that rules out any match.
    pub fn isDone(self: Input) bool {
        return self.span.start > self.span.end;
    }

    pub fn isCharBoundary(self: Input, offset: usize) bool {
        return @import("util/utf8.zig").isBoundary(self.haystack, offset);
    }
};

/// A set of pattern IDs, for "which patterns matched" queries.
pub const PatternSet = struct {
    bits: std.DynamicBitSetUnmanaged = .{},
    count: usize = 0,

    pub fn init(gpa: std.mem.Allocator, capacity: usize) !PatternSet {
        return .{ .bits = try std.DynamicBitSetUnmanaged.initEmpty(gpa, capacity) };
    }
    pub fn deinit(self: *PatternSet, gpa: std.mem.Allocator) void {
        self.bits.deinit(gpa);
    }
    pub fn insert(self: *PatternSet, pid: PatternID) void {
        if (!self.bits.isSet(pid)) {
            self.bits.set(pid);
            self.count += 1;
        }
    }
    pub fn contains(self: *const PatternSet, pid: PatternID) bool {
        return self.bits.isSet(pid);
    }
    pub fn isEmpty(self: *const PatternSet) bool {
        return self.count == 0;
    }
    pub fn isFull(self: *const PatternSet) bool {
        return self.count == self.bits.bit_length;
    }
    pub fn clear(self: *PatternSet) void {
        self.bits.unsetAll();
        self.count = 0;
    }
};
