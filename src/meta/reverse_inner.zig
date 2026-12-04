//! Inner literals for the reverse inner strategy.
//!
//! For a regex like `\w+\s+Holmes\s+\w+` no prefix or suffix literal exists,
//! but every match contains `Holmes`. The strategy finds the literal with a
//! fast prefilter, scans backwards from it with a reverse DFA of the part
//! before it (`\w+\s+`) to find the match start, then scans forwards with
//! the whole regex from that start to find the end.
//!
//! This module splits the regex: it looks for a top-level concatenation,
//! takes the first child (after the first) with a fast literal prefilter,
//! and returns the prefilter plus the concatenation of the children before
//! it. At least one of the literals must occur in every match, and the
//! prefix HIR must be everything the regex matches before them.
//!
//! Port of `regex-automata::meta::reverse_inner` (MIT/Apache-2.0), by
//! Andrew Gallant. See THIRD_PARTY.md.

const std = @import("std");
const hir_mod = @import("../syntax/hir.zig");
const literal = @import("../literal/literal.zig");
const Prefilter = @import("../prefilter/prefilter.zig").Prefilter;
const prefix_proof = @import("prefix.zig");
const Hir = hir_mod.Hir;
const Allocator = std.mem.Allocator;

/// True when no match can start earlier than the one a reverse scan of
/// `concat_prefix` finds from the first occurrence of any of `literals`.
pub fn hasNoEarlierMatch(concat_prefix: *const Hir, literals: []const []const u8) bool {
    if (literals.len == 0) return false;
    for (literals) |l| if (l.len == 0) return false;
    // With one literal, an occurrence crossing the prefix boundary must
    // overlap another occurrence of that literal, which needs the prefix
    // to consume every distinct byte of it. That reasoning fails when one
    // literal can cross into a different one.
    if (literals.len == 1 and !prefix_proof.hirCanContainLiteral(concat_prefix, literals[0])) return true;
    if (prefix_proof.hirHasFixedLength(concat_prefix)) return true;
    if (prefix_proof.hasDisjointClassSeparator(concat_prefix, literals)) return true;
    return false;
}

/// An inner-literal prefilter and the regex before the literal.
pub const InnerPrefilter = struct {
    /// Everything before the literals. Lives in the arena given to `init`.
    prefix: Hir,
    /// Owned; free with `deinit`.
    pre: Prefilter,
    /// The literals `pre` searches for. Lives in the arena.
    literals: []const []const u8,

    /// `gpa` owns the prefilter; `arena` holds the HIR and literals.
    /// Leftmost-first semantics only. Null when nothing useful is found.
    pub fn init(gpa: Allocator, arena: Allocator, hirs: []const Hir) Allocator.Error!?InnerPrefilter {
        if (hirs.len != 1) return null;
        const concat = (try topConcat(arena, &hirs[0])) orelse return null;
        // Skip the first child: if it had a good prefix literal, the core
        // prefilter would already be fast and we would not be here.
        for (1..concat.len) |i| {
            var first = (try prefilterWithLiterals(gpa, arena, &concat[i])) orelse continue;
            // The strategy costs a reverse and a forward scan per
            // candidate, so a slow prefilter is not worth it.
            if (!first.pre.isFast()) {
                first.pre.deinit(gpa);
                continue;
            }
            errdefer first.pre.deinit(gpa);
            const concat_suffix = try Hir.concat(arena, concat[i..]);
            const concat_prefix = try Hir.concat(arena, concat[0..i]);
            // The whole suffix may give a more discriminating prefilter.
            // Only tried here, so the loop stays linear in the concat.
            if (try prefilterWithLiterals(gpa, arena, &concat_suffix)) |second| {
                var s = second;
                if (s.pre.isFast()) {
                    first.pre.deinit(gpa);
                    first = s;
                } else s.pre.deinit(gpa);
            }
            return .{ .prefix = concat_prefix, .pre = first.pre, .literals = first.literals };
        }
        return null;
    }
};

const WithLiterals = struct { pre: Prefilter, literals: []const []const u8 };

/// A prefilter from the prefix literals of `h`, tuned to be fast: false
/// positives cost much more here than for a plain prefix prefilter.
fn prefilterWithLiterals(gpa: Allocator, arena: Allocator, h: *const Hir) Allocator.Error!?WithLiterals {
    const ex: literal.Extractor = .{ .kind = .prefix };
    var seq = try ex.extract(arena, h);
    // Inner literals are never exact, though the extractor can't know it.
    // Optimization weighs "all exact" highly, which would e.g. turn an
    // ASCII `\s` into a set of single-byte literals.
    seq.makeInexact();
    try seq.optimizeForPrefixByPreference(arena);
    const lits = seq.literals() orelse return null;
    const bytes = try arena.alloc([]const u8, lits.len);
    for (lits, bytes) |l, *b| b.* = try arena.dupe(u8, l.asBytes());
    const pre = (Prefilter.init(gpa, bytes, .leftmost_first) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }) orelse return null;
    return .{ .pre = pre, .literals = bytes };
}

/// The children of a top-level concatenation, looking through capture
/// groups, with every capture group removed (flattened). Groups never
/// change whether a match occurs, and the reverse scan doesn't use them.
fn topConcat(arena: Allocator, h0: *const Hir) Allocator.Error!?[]const Hir {
    var h = h0;
    while (true) switch (h.kind) {
        .capture => |cap| h = cap.sub,
        .concat => |subs| {
            const flat = try arena.alloc(Hir, subs.len);
            for (subs, flat) |*s, *f| f.* = try flatten(arena, s);
            // `Hir.concat` may simplify the concatenation away.
            const c = try Hir.concat(arena, flat);
            return switch (c.kind) {
                .concat => |xs| xs,
                else => null,
            };
        },
        else => return null,
    };
}

/// A copy of `h` without capture groups.
fn flatten(arena: Allocator, h: *const Hir) Allocator.Error!Hir {
    return switch (h.kind) {
        .empty => Hir.empty(),
        .literal => |b| Hir.literal(b),
        .class => |c| try Hir.class(arena, c),
        .look => |l| Hir.look(l),
        .repetition => |rep| blk: {
            var r = rep;
            r.sub = try hir_mod.boxed(arena, try flatten(arena, rep.sub));
            break :blk try Hir.repetition(arena, r);
        },
        .capture => |cap| try flatten(arena, cap.sub),
        .alternation => |xs| try Hir.alternation(arena, try flattenAll(arena, xs)),
        .concat => |xs| try Hir.concat(arena, try flattenAll(arena, xs)),
    };
}

fn flattenAll(arena: Allocator, xs: []const Hir) Allocator.Error![]const Hir {
    const out = try arena.alloc(Hir, xs.len);
    for (xs, out) |*x, *o| o.* = try flatten(arena, x);
    return out;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const syntax = @import("../syntax/syntax.zig");

test "inner prefilter splits at the first fast literal" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try syntax.parse(a, "(\\w+)\\s+(Holmes)\\s+\\w+", .{}, null);
    var ip = (try InnerPrefilter.init(gpa, a, &.{h})).?;
    defer ip.pre.deinit(gpa);
    try testing.expect(Hir.eql(ip.prefix, try syntax.parse(a, "\\w+\\s+", .{}, null)));
    try testing.expectEqual(@as(usize, 1), ip.literals.len);
    try testing.expectEqualStrings("Holmes", ip.literals[0]);
    try testing.expect(hasNoEarlierMatch(&ip.prefix, ip.literals));

    // No top-level concatenation.
    try testing.expect((try InnerPrefilter.init(gpa, a, &.{try syntax.parse(a, "\\w+", .{}, null)})) == null);
    // Several patterns.
    const two = [_]Hir{ try syntax.parse(a, "\\w+@\\w+", .{}, null), try syntax.parse(a, "\\w+#\\w+", .{}, null) };
    try testing.expect((try InnerPrefilter.init(gpa, a, &two)) == null);

    // `a.*@\w+`: the prefix can contain `@`, and isn't fixed or separated.
    const h2 = try syntax.parse(a, "a.*@\\w+", .{}, null);
    var ip2 = (try InnerPrefilter.init(gpa, a, &.{h2})).?;
    defer ip2.pre.deinit(gpa);
    try testing.expect(!hasNoEarlierMatch(&ip2.prefix, ip2.literals));
}
