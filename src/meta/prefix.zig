//! Cheap HIR proofs that literal candidate order is compatible with regex
//! match order.
//!
//! The reverse suffix and reverse inner strategies scan for a required
//! literal and then confirm the surrounding regex. They report the first
//! confirmed candidate, which is only right when no earlier match could be
//! confirmed from a later candidate. These proofs establish that. They are
//! conservative: when they cannot prove it, the strategy is not used.
//!
//! Port of `regex-automata::meta::prefix` (MIT/Apache-2.0), by Andrew
//! Gallant. See THIRD_PARTY.md.

const std = @import("std");
const hir_mod = @import("../syntax/hir.zig");
const Hir = hir_mod.Hir;
const Class = hir_mod.Class;
const URange = hir_mod.URange;
const BRange = hir_mod.BRange;

/// True when `h` can match some string containing every byte in `lit`.
///
/// Deliberately low precision: if every byte of the literal can be consumed
/// somewhere in `h`, it assumes the literal may occur inside a match.
pub fn hirCanContainLiteral(h: *const Hir, lit: []const u8) bool {
    for (lit) |b| if (!hirCanConsumeByte(h, b)) return false;
    return true;
}

/// True when every match of `h` has the same, finite length.
pub fn hirHasFixedLength(h: *const Hir) bool {
    const min = h.props.minimum_len orelse return false;
    const max = h.props.maximum_len orelse return false;
    return min == max;
}

/// True when an edge of `prefix` is a required separator between the start
/// of a match and each literal candidate.
///
/// `prefix` must be a concatenation whose first or last consuming child is
/// a class, or a repetition of a class with a minimum of at least one. Call
/// that child `S`. `S` must be disjoint from everything the other children
/// can consume and from every byte (or codepoint) of every literal. Then a
/// reverse search cannot slide `S` across the rest of the prefix or a
/// literal, so an earlier candidate cannot give a later match start.
///
/// Example: prefix `\w+\s+` with literal `Holmes`. The trailing `\s+` is
/// required, disjoint from `\w+` and from `Holmes`.
pub fn hasDisjointClassSeparator(prefix: *const Hir, literals: []const []const u8) bool {
    const hirs = switch (uncapture(prefix).kind) {
        .concat => |xs| if (xs.len >= 2) xs else return false,
        else => return false,
    };
    var first: ?usize = null;
    var last: usize = 0;
    for (hirs, 0..) |*x, i| {
        if (hirMatchesEmptyOnly(x)) continue;
        if (first == null) first = i;
        last = i;
    }
    const f = first orelse return false;
    return separatorAt(hirs, last, literals) or (f != last and separatorAt(hirs, f, literals));
}

fn separatorAt(hirs: []const Hir, separator: usize, literals: []const []const u8) bool {
    const cls = requiredClass(&hirs[separator]) orelse return false;
    for (literals) |lit| if (!classIsDisjointFromLiteral(cls, lit)) return false;
    for (hirs, 0..) |*x, i| {
        if (i != separator and !hirIsDisjointFromClass(x, cls)) return false;
    }
    return true;
}

fn hirMatchesEmptyOnly(h: *const Hir) bool {
    return h.props.maximum_len == @as(?usize, 0);
}

fn requiredClass(h0: *const Hir) ?Class {
    const h = uncapture(h0);
    return switch (h.kind) {
        .class => |c| c,
        .repetition => |rep| if (rep.min > 0) switch (uncapture(rep.sub).kind) {
            .class => |c| c,
            else => null,
        } else null,
        else => null,
    };
}

fn hirIsDisjointFromClass(h: *const Hir, separator: Class) bool {
    return switch (h.kind) {
        .empty, .look => true,
        .literal => |lit| classIsDisjointFromLiteral(separator, lit),
        .class => |c| classesAreDisjoint(c, separator),
        .repetition => |rep| hirIsDisjointFromClass(rep.sub, separator),
        .capture => |cap| hirIsDisjointFromClass(cap.sub, separator),
        .concat, .alternation => |xs| for (xs) |*x| {
            if (!hirIsDisjointFromClass(x, separator)) break false;
        } else true,
    };
}

fn uncapture(h0: *const Hir) *const Hir {
    var h = h0;
    while (h.kind == .capture) h = h.kind.capture.sub;
    return h;
}

/// Sorted, non-overlapping ranges have an empty intersection.
fn rangesAreDisjoint(comptime R: type, a: []const R, b: []const R) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (a[i].end < b[j].start) {
            i += 1;
        } else if (b[j].end < a[i].start) {
            j += 1;
        } else return false;
    }
    return true;
}

fn classesAreDisjoint(left: Class, right: Class) bool {
    return switch (left) {
        .bytes => |l| switch (right) {
            .bytes => |r| rangesAreDisjoint(BRange, l, r),
            .unicode => false,
        },
        .unicode => |l| switch (right) {
            .unicode => |r| rangesAreDisjoint(URange, l, r),
            .bytes => false,
        },
    };
}

fn classIsDisjointFromLiteral(cls: Class, lit: []const u8) bool {
    switch (cls) {
        .bytes => |rs| {
            for (lit) |b| if (contains(BRange, rs, b)) return false;
            return true;
        },
        .unicode => |rs| {
            const view = std.unicode.Utf8View.init(lit) catch return false;
            var it = view.iterator();
            while (it.nextCodepoint()) |c| if (contains(URange, rs, c)) return false;
            return true;
        },
    }
}

fn hirCanConsumeByte(h: *const Hir, byte: u8) bool {
    return switch (h.kind) {
        .empty, .look => false,
        .literal => |lit| std.mem.indexOfScalar(u8, lit, byte) != null,
        .class => |c| switch (c) {
            .bytes => |rs| contains(BRange, rs, byte),
            // Literals are checked byte by byte, so a non-ASCII byte is
            // assumed to be consumable by any Unicode class. Given how
            // common `\w` is, this is not a terrible approximation.
            .unicode => |rs| byte > 0x7F or contains(URange, rs, byte),
        },
        .repetition => |rep| hirCanConsumeByte(rep.sub, byte),
        .capture => |cap| hirCanConsumeByte(cap.sub, byte),
        .concat, .alternation => |xs| for (xs) |*x| {
            if (hirCanConsumeByte(x, byte)) break true;
        } else false,
    };
}

fn contains(comptime R: type, rs: []const R, c: anytype) bool {
    for (rs) |r| if (r.start <= c and c <= r.end) return true;
    return false;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const syntax = @import("../syntax/syntax.zig");

fn parse(arena: std.mem.Allocator, p: []const u8) !Hir {
    return syntax.parse(arena, p, .{}, null);
}

test "prefix proofs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(!hirCanContainLiteral(&try parse(a, "\\d+"), "XYZ"));
    try testing.expect(hirCanContainLiteral(&try parse(a, "[a-z]+"), "ing"));
    try testing.expect(hirCanContainLiteral(&try parse(a, "\\w+"), "\xc3\xa9"));

    try testing.expect(hirHasFixedLength(&try parse(a, "(?:ab|cd)")));
    try testing.expect(hirHasFixedLength(&try parse(a, "[A-Z][0-9]")));
    try testing.expect(!hirHasFixedLength(&try parse(a, "a{1,3}")));
    try testing.expect(!hirHasFixedLength(&try parse(a, "a*")));

    const holmes: []const []const u8 = &.{"Holmes"};
    try testing.expect(hasDisjointClassSeparator(&try parse(a, "\\w+\\s+"), holmes));
    try testing.expect(hasDisjointClassSeparator(&try parse(a, "(\\w+)(\\s+)"), holmes));
    try testing.expect(hasDisjointClassSeparator(&try parse(a, "\\s[A-Za-z]{0,12}"), &.{"ing"}));
    try testing.expect(!hasDisjointClassSeparator(&try parse(a, "\\w+\\s*"), holmes));
    try testing.expect(!hasDisjointClassSeparator(&try parse(a, "\\w+\\w+"), holmes));
    try testing.expect(!hasDisjointClassSeparator(&try parse(a, "[a-z]+[0-9a]+"), &.{"xyz"}));
    try testing.expect(!hasDisjointClassSeparator(&try parse(a, "[a-z]+[0-9]+"), &.{"a1"}));
}
