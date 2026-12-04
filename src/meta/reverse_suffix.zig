//! The safety check of the reverse suffix strategy.
//!
//! The strategy finds the first occurrence of the regex's suffix literal,
//! then scans backwards from it for the match start. It reports the first
//! candidate that confirms. That is only the leftmost match if no match
//! that starts earlier can end at a later occurrence of the suffix. For
//! example `.abb|b` on `zzzabbz`: the first `b` confirms as `b` (4..5), but
//! the leftmost match is `zabb` (2..6) (rust-lang/regex#1354).
//! `hasNoEarlierMatch` proves the property, conservatively.
//!
//! Port of `regex-automata::meta::reverse_suffix` (MIT/Apache-2.0), by
//! Andrew Gallant. See THIRD_PARTY.md.

const std = @import("std");
const hir_mod = @import("../syntax/hir.zig");
const prefix = @import("prefix.zig");
const Hir = hir_mod.Hir;
const Allocator = std.mem.Allocator;

/// True when no match can start earlier than the one a reverse scan finds
/// from the first occurrence of `suffix`. Always false unless there is
/// exactly one pattern. HIR built here lives in `arena`.
pub fn hasNoEarlierMatch(arena: Allocator, hirs: []const Hir, suffix: []const u8) Allocator.Error!bool {
    if (hirs.len != 1 or suffix.len == 0) return false;
    const rest = (try stripLiteralSuffix(arena, &hirs[0], suffix)) orelse return false;
    // A fixed-length prefix pins the start to the literal.
    if (prefix.hirHasFixedLength(&rest)) return true;
    if (prefix.hasDisjointClassSeparator(&rest, &.{suffix})) return true;
    if (!prefix.hirCanContainLiteral(&rest, suffix)) return true;
    return false;
}

/// Strip `suffix` from the end of `h` and return what remains. Conservative:
/// null when the structure of `h` makes the suffix hard to remove, even if
/// every match does end with it.
pub fn stripLiteralSuffix(arena: Allocator, h: *const Hir, suffix: []const u8) Allocator.Error!?Hir {
    const r = (try stripAt(arena, h, suffix, suffix.len)) orelse return null;
    return if (r.cursor == 0) r.hir else null;
}

const Stripped = struct { hir: Hir, cursor: usize };

/// Strip a trailing part of `suffix[0..cursor]` from the end of `h`. The
/// returned cursor marks what is left to strip; it may be non-zero only
/// when the returned HIR cannot consume any bytes, so a concatenation can
/// continue with its preceding child without losing adjacency.
fn stripAt(arena: Allocator, h: *const Hir, suffix: []const u8, cursor: usize) Allocator.Error!?Stripped {
    if (cursor == 0) return .{ .hir = h.*, .cursor = 0 };
    switch (h.kind) {
        .literal => |bytes| {
            var n: usize = 0;
            while (n < bytes.len and n < cursor and bytes[bytes.len - n - 1] == suffix[cursor - n - 1]) n += 1;
            if (n == 0 or (n < bytes.len and n < cursor)) return null;
            return .{ .hir = Hir.literal(bytes[0 .. bytes.len - n]), .cursor = cursor - n };
        },
        .capture => |cap| return stripAt(arena, cap.sub, suffix, cursor),
        .concat => |xs| {
            const parts = try arena.dupe(Hir, xs);
            var cur = cursor;
            var i = parts.len;
            while (i > 0) {
                i -= 1;
                const r = (try stripAt(arena, &parts[i], suffix, cur)) orelse return null;
                if (r.cursor == cur) return null;
                parts[i] = r.hir;
                cur = r.cursor;
                if (cur == 0) break;
            }
            return .{ .hir = try Hir.concat(arena, parts), .cursor = cur };
        },
        .repetition => |rep| return stripRepetition(arena, rep, suffix, cursor),
        else => return null,
    }
}

fn stripRepetition(arena: Allocator, rep: hir_mod.Repetition, suffix: []const u8, cursor0: usize) Allocator.Error!?Stripped {
    var min = rep.min;
    var max = rep.max;
    var cursor = cursor0;
    var tail: std.ArrayList(Hir) = .empty;
    while (cursor > 0) {
        if (min == 0) return null;
        const r = (try stripAt(arena, rep.sub, suffix, cursor)) orelse return null;
        if (r.cursor == cursor) return null;
        min -|= 1;
        if (max) |m| max = m -| 1;
        if (r.hir.kind != .empty) try tail.append(arena, r.hir);
        cursor = r.cursor;
    }
    const rest = try Hir.repetition(arena, .{ .min = min, .max = max, .greedy = rep.greedy, .sub = rep.sub });
    var parts: std.ArrayList(Hir) = .empty;
    if (rest.kind != .empty) try parts.append(arena, rest);
    std.mem.reverse(Hir, tail.items);
    try parts.appendSlice(arena, tail.items);
    return .{ .hir = try Hir.concat(arena, parts.items), .cursor = 0 };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const syntax = @import("../syntax/syntax.zig");

fn expectStrip(pattern: []const u8, suffix: []const u8, expected: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try syntax.parse(a, pattern, .{}, null);
    const got = try stripLiteralSuffix(a, &h, suffix);
    if (expected) |e| {
        const want = try syntax.parse(a, e, .{}, null);
        testing.expect(got != null and Hir.eql(got.?, want)) catch |err| {
            std.debug.print("strip {s} by {s}: want {s}\n", .{ pattern, suffix, e });
            return err;
        };
    } else {
        testing.expect(got == null) catch |err| {
            std.debug.print("strip {s} by {s}: want null\n", .{ pattern, suffix });
            return err;
        };
    }
}

test "strip literal suffix (Rust's cases)" {
    try expectStrip("foobar", "bar", "foo");
    try expectStrip("foobar", "foobar", "");
    try expectStrip("foobar", "", "foobar");
    try expectStrip(".+foo(bar)", "foobar", ".+");
    try expectStrip(".+(?:ab){2}cd", "ababcd", ".+");
    try expectStrip("a(?:)cd", "acd", "");
    try expectStrip("az{0}cd", "acd", "");
    try expectStrip("az{2}cd", "acd", null);
    try expectStrip("az{0,2}cd", "acd", null);
    try expectStrip("x(?:ab){3}", "bab", "xaba");
    try expectStrip("x(?:ab){2,}", "bab", "x(?:ab)*a");
    try expectStrip("foobar", "baz", null);
    try expectStrip("foobar", "xfoobar", null);
    try expectStrip("foo[a-z]", "a", null);
    try expectStrip("foo(xbar)", "foobar", null);
    try expectStrip("x(?:ab)*cd", "abcd", null);
}

fn noEarlier(pattern: []const u8, suffix: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const h = try syntax.parse(arena.allocator(), pattern, .{}, null);
    return hasNoEarlierMatch(arena.allocator(), &.{h}, suffix);
}

test "has no earlier match" {
    try testing.expect(try noEarlier("\\d+XYZ", "XYZ"));
    try testing.expect(try noEarlier("[a-q][^u-z]{13}x", "x"));
    try testing.expect(try noEarlier("[A-Z][0-9]XYZ", "XYZ"));
    try testing.expect(try noEarlier("\\w+\\s+Holmes", "Holmes"));
    try testing.expect(try noEarlier("\\w+ jumps", " jumps"));
    // Alternations are not stripped: `.abb|b` (rust-lang/regex#1354).
    try testing.expect(!try noEarlier(".abb|b", "b"));
    try testing.expect(!try noEarlier("a-ing-ing|ing", "ing"));
    try testing.expect(!try noEarlier("\\w+\\w+Holmes", "Holmes"));
    try testing.expect(!try noEarlier("[a-z]+ing", "ing"));
    try testing.expect(!try noEarlier("(?:[a-wyz]{3}|[a-wyz]).b", "b"));
}
