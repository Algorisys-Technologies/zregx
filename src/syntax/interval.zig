//! Sets of inclusive ranges, kept sorted, non-overlapping and non-adjacent.
//! Used for character classes over codepoints (`u21`) and bytes (`u8`).
//!
//! Follows `regex-syntax::hir::interval` (MIT/Apache-2.0).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// An inclusive range `[start, end]` of `T` values.
pub fn Range(comptime T: type) type {
    return struct {
        start: T,
        end: T,

        /// A range from `a` to `b`. The ends are swapped if `a > b`.
        pub fn init(a: T, b: T) @This() {
            return if (a <= b) .{ .start = a, .end = b } else .{ .start = b, .end = a };
        }
    };
}

/// Bounds of the domain, with the surrogate gap for codepoints.
fn Bound(comptime T: type) type {
    return struct {
        const min: T = 0;
        const max: T = if (T == u21) 0x10FFFF else std.math.maxInt(T);

        fn inc(x: T) T {
            if (T == u21 and x == 0xD7FF) return 0xE000;
            return x + 1;
        }
        fn dec(x: T) T {
            if (T == u21 and x == 0xE000) return 0xD7FF;
            return x - 1;
        }
    };
}

/// A set of `T` values, stored as sorted, non-overlapping ranges. Set
/// operations keep this canonical form.
pub fn IntervalSet(comptime T: type) type {
    return struct {
        const Self = @This();
        /// The range type that this set stores.
        pub const R = Range(T);
        const B = Bound(T);

        ranges: std.ArrayList(R) = .empty,

        /// Frees the memory of the set.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.ranges.deinit(gpa);
        }

        /// Returns a copy of the set. The caller owns the copy.
        pub fn clone(self: *const Self, gpa: Allocator) Allocator.Error!Self {
            return .{ .ranges = try self.ranges.clone(gpa) };
        }

        /// Builds a set from ranges in any order. The ranges are copied and
        /// made canonical.
        pub fn fromSlice(gpa: Allocator, rs: []const R) Allocator.Error!Self {
            var s: Self = .{};
            try s.ranges.appendSlice(gpa, rs);
            s.canonicalize();
            return s;
        }

        /// The ranges of the set, sorted and non-overlapping.
        pub fn items(self: *const Self) []const R {
            return self.ranges.items;
        }

        /// Whether the set has no members.
        pub fn isEmpty(self: *const Self) bool {
            return self.ranges.items.len == 0;
        }

        /// Add a range. Call `canonicalize` (or a set operation) afterwards.
        pub fn push(self: *Self, gpa: Allocator, r: R) Allocator.Error!void {
            try self.ranges.append(gpa, r);
            self.canonicalize();
        }

        /// Sorts the ranges and merges those that overlap or touch.
        pub fn canonicalize(self: *Self) void {
            const rs = self.ranges.items;
            if (rs.len <= 1) return;
            std.mem.sort(R, rs, {}, lessThan);
            var w: usize = 0;
            for (rs[1..]) |r| {
                const last = &rs[w];
                // Merge overlapping or adjacent ranges.
                // Codepoints U+D7FF and U+E000 count as adjacent.
                if (last.end == B.max or r.start <= B.inc(last.end)) {
                    if (r.end > last.end) last.end = r.end;
                } else {
                    w += 1;
                    rs[w] = r;
                }
            }
            self.ranges.shrinkRetainingCapacity(w + 1);
        }

        fn lessThan(_: void, a: R, b: R) bool {
            return a.start < b.start or (a.start == b.start and a.end < b.end);
        }

        /// Adds every member of `other` to this set.
        pub fn unionWith(self: *Self, gpa: Allocator, other: *const Self) Allocator.Error!void {
            try self.ranges.appendSlice(gpa, other.ranges.items);
            self.canonicalize();
        }

        /// Keeps only the members that are also in `other`.
        pub fn intersect(self: *Self, gpa: Allocator, other: *const Self) Allocator.Error!void {
            var out: std.ArrayList(R) = .empty;
            errdefer out.deinit(gpa);
            const a = self.ranges.items;
            const b = other.ranges.items;
            var i: usize = 0;
            var j: usize = 0;
            while (i < a.len and j < b.len) {
                const lo = @max(a[i].start, b[j].start);
                const hi = @min(a[i].end, b[j].end);
                if (lo <= hi) try out.append(gpa, .{ .start = lo, .end = hi });
                if (a[i].end < b[j].end) i += 1 else j += 1;
            }
            self.ranges.deinit(gpa);
            self.ranges = out;
        }

        /// Removes every member of `other` from this set.
        pub fn difference(self: *Self, gpa: Allocator, other: *const Self) Allocator.Error!void {
            var out: std.ArrayList(R) = .empty;
            errdefer out.deinit(gpa);
            const b = other.ranges.items;
            var j: usize = 0;
            for (self.ranges.items) |r0| {
                var r = r0;
                var alive = true;
                // Skip `other` ranges entirely below r.
                while (j < b.len and b[j].end < r.start) j += 1;
                var k = j;
                while (k < b.len and b[k].start <= r.end) : (k += 1) {
                    if (b[k].start > r.start) {
                        try out.append(gpa, .{ .start = r.start, .end = B.dec(b[k].start) });
                    }
                    if (b[k].end >= r.end) {
                        alive = false;
                        break;
                    }
                    r.start = B.inc(b[k].end);
                }
                if (alive) try out.append(gpa, r);
            }
            self.ranges.deinit(gpa);
            self.ranges = out;
        }

        /// Keeps the members that are in exactly one of the two sets.
        pub fn symmetricDifference(self: *Self, gpa: Allocator, other: *const Self) Allocator.Error!void {
            var inter = try self.clone(gpa);
            defer inter.deinit(gpa);
            try inter.intersect(gpa, other);
            try self.unionWith(gpa, other);
            try self.difference(gpa, &inter);
        }

        /// Replaces the set with its complement over the whole domain. For
        /// codepoints the surrogates stay out.
        pub fn negate(self: *Self, gpa: Allocator) Allocator.Error!void {
            var out: std.ArrayList(R) = .empty;
            errdefer out.deinit(gpa);
            const rs = self.ranges.items;
            if (rs.len == 0) {
                try out.append(gpa, .{ .start = B.min, .end = B.max });
            } else {
                if (rs[0].start > B.min) try out.append(gpa, .{ .start = B.min, .end = B.dec(rs[0].start) });
                for (rs[1..], 0..) |r, idx| {
                    try out.append(gpa, .{ .start = B.inc(rs[idx].end), .end = B.dec(r.start) });
                }
                if (rs[rs.len - 1].end < B.max) try out.append(gpa, .{ .start = B.inc(rs[rs.len - 1].end), .end = B.max });
            }
            self.ranges.deinit(gpa);
            self.ranges = out;
        }

        /// Whether both sets have the same members.
        pub fn eql(self: *const Self, other: *const Self) bool {
            if (self.ranges.items.len != other.ranges.items.len) return false;
            for (self.ranges.items, other.ranges.items) |a, b| {
                if (a.start != b.start or a.end != b.end) return false;
            }
            return true;
        }

        /// Whether every member is below 0x80.
        pub fn isAscii(self: *const Self) bool {
            const rs = self.ranges.items;
            return rs.len == 0 or rs[rs.len - 1].end <= 0x7F;
        }

        /// Whether `x` is a member. Uses a binary search.
        pub fn contains(self: *const Self, x: T) bool {
            const rs = self.ranges.items;
            var lo: usize = 0;
            var hi: usize = rs.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (x < rs[mid].start) hi = mid else if (x > rs[mid].end) lo = mid + 1 else return true;
            }
            return false;
        }
    };
}

const testing = std.testing;

test "interval set operations" {
    const gpa = testing.allocator;
    const S = IntervalSet(u8);
    var a = try S.fromSlice(gpa, &.{ .{ .start = 'a', .end = 'z' }, .{ .start = '0', .end = '9' } });
    defer a.deinit(gpa);
    var b = try S.fromSlice(gpa, &.{.{ .start = 'm', .end = 'p' }});
    defer b.deinit(gpa);

    var d = try a.clone(gpa);
    defer d.deinit(gpa);
    try d.difference(gpa, &b);
    try testing.expectEqualSlices(S.R, &.{ .{ .start = '0', .end = '9' }, .{ .start = 'a', .end = 'l' }, .{ .start = 'q', .end = 'z' } }, d.items());

    var x = try a.clone(gpa);
    defer x.deinit(gpa);
    try x.intersect(gpa, &b);
    try testing.expectEqualSlices(S.R, &.{.{ .start = 'm', .end = 'p' }}, x.items());

    var n = try b.clone(gpa);
    defer n.deinit(gpa);
    try n.negate(gpa);
    try testing.expectEqualSlices(S.R, &.{ .{ .start = 0, .end = 'l' }, .{ .start = 'q', .end = 255 } }, n.items());

    var sd = try S.fromSlice(gpa, &.{.{ .start = 'a', .end = 'g' }});
    defer sd.deinit(gpa);
    var sd2 = try S.fromSlice(gpa, &.{.{ .start = 'b', .end = 'h' }});
    defer sd2.deinit(gpa);
    try sd.symmetricDifference(gpa, &sd2);
    try testing.expectEqualSlices(S.R, &.{ .{ .start = 'a', .end = 'a' }, .{ .start = 'h', .end = 'h' } }, sd.items());
}

test "codepoint negation skips surrogates" {
    const gpa = testing.allocator;
    const S = IntervalSet(u21);
    var s = try S.fromSlice(gpa, &.{.{ .start = 0, .end = 0xD7FF }});
    defer s.deinit(gpa);
    try s.negate(gpa);
    try testing.expectEqualSlices(S.R, &.{.{ .start = 0xE000, .end = 0x10FFFF }}, s.items());
}
