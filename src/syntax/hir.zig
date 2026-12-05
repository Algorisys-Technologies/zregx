//! High-level intermediate representation (HIR).
//!
//! The translator turns the AST into HIR. Flags are resolved, case folding is
//! applied, and Unicode classes become explicit ranges. HIR is what the NFA
//! compiler and literal extractor consume.
//!
//! Construct HIR only through the smart constructors (`Hir.concat`,
//! `Hir.alternation`, ...). They simplify as they build, the way
//! `regex-syntax::hir` (MIT/Apache-2.0) does, and keep `props` correct.
//! All nodes live in an arena.

const std = @import("std");
const interval = @import("interval.zig");
const Allocator = std.mem.Allocator;

/// A range of Unicode codepoints, used by Unicode classes.
pub const URange = interval.Range(u21);
/// A range of bytes, used by byte classes.
pub const BRange = interval.Range(u8);

/// A zero-width assertion.
pub const Look = enum(u5) {
    start, // \A
    end, // \z
    start_lf, // (?m:^)
    end_lf, // (?m:$)
    start_crlf, // (?mR:^)
    end_crlf, // (?mR:$)
    word_ascii, // (?-u:\b)
    word_ascii_negate, // (?-u:\B)
    word_unicode, // \b
    word_unicode_negate, // \B
    word_start_ascii, // (?-u:\b{start})
    word_end_ascii, // (?-u:\b{end})
    word_start_unicode, // \b{start}
    word_end_unicode, // \b{end}
    word_start_half_ascii, // (?-u:\b{start-half})
    word_end_half_ascii, // (?-u:\b{end-half})
    word_start_half_unicode, // \b{start-half}
    word_end_half_unicode, // \b{end-half}

    /// The bit for this assertion in a `LookSet`.
    pub fn bit(self: Look) u32 {
        return @as(u32, 1) << @backingInt(self);
    }

    /// The assertion that holds when the haystack is read backwards.
    pub fn reversed(self: Look) Look {
        return switch (self) {
            .start => .end,
            .end => .start,
            .start_lf => .end_lf,
            .end_lf => .start_lf,
            .start_crlf => .end_crlf,
            .end_crlf => .start_crlf,
            .word_start_ascii => .word_end_ascii,
            .word_end_ascii => .word_start_ascii,
            .word_start_unicode => .word_end_unicode,
            .word_end_unicode => .word_start_unicode,
            .word_start_half_ascii => .word_end_half_ascii,
            .word_end_half_ascii => .word_start_half_ascii,
            .word_start_half_unicode => .word_end_half_unicode,
            .word_end_half_unicode => .word_start_half_unicode,
            else => self,
        };
    }

    /// Whether this is a Unicode word assertion. These need Unicode word
    /// tables, which some engines cannot use.
    pub fn isUnicodeWord(self: Look) bool {
        return switch (self) {
            .word_unicode, .word_unicode_negate, .word_start_unicode, .word_end_unicode, .word_start_half_unicode, .word_end_half_unicode => true,
            else => false,
        };
    }
};

/// A set of assertions, stored as a bit set so union and test are cheap.
pub const LookSet = struct {
    bits: u32 = 0,

    /// The set with no assertions.
    pub const empty: LookSet = .{};
    /// The set with every assertion.
    pub const full: LookSet = .{ .bits = std.math.maxInt(u32) };

    /// A set that holds only `l`.
    pub fn singleton(l: Look) LookSet {
        return .{ .bits = l.bit() };
    }
    /// Whether `l` is in the set.
    pub fn contains(self: LookSet, l: Look) bool {
        return self.bits & l.bit() != 0;
    }
    /// Returns a copy of the set with `l` added.
    pub fn insert(self: LookSet, l: Look) LookSet {
        return .{ .bits = self.bits | l.bit() };
    }
    /// Returns the union of the two sets.
    pub fn unionWith(self: LookSet, o: LookSet) LookSet {
        return .{ .bits = self.bits | o.bits };
    }
    /// Returns the intersection of the two sets.
    pub fn intersect(self: LookSet, o: LookSet) LookSet {
        return .{ .bits = self.bits & o.bits };
    }
    /// Whether the set has no assertions.
    pub fn isEmpty(self: LookSet) bool {
        return self.bits == 0;
    }
    /// Whether the set has any word assertion, ASCII or Unicode.
    pub fn containsWord(self: LookSet) bool {
        const word_bits: u32 = comptime blk: {
            var b: u32 = 0;
            for (6..18) |i| b |= @as(u32, 1) << i;
            break :blk b;
        };
        return self.bits & word_bits != 0;
    }
    /// Whether the set has any Unicode word assertion.
    pub fn containsWordUnicode(self: LookSet) bool {
        inline for (.{ Look.word_unicode, .word_unicode_negate, .word_start_unicode, .word_end_unicode, .word_start_half_unicode, .word_end_half_unicode }) |l| {
            if (self.contains(l)) return true;
        }
        return false;
    }
    /// Whether the set has a line anchor (`(?m:^)` or `(?m:$)`, with or without
    /// CRLF mode).
    pub fn containsAnchorLine(self: LookSet) bool {
        return self.contains(.start_lf) or self.contains(.end_lf) or self.contains(.start_crlf) or self.contains(.end_crlf);
    }
};

/// A character class: sorted ranges of codepoints or of bytes.
pub const Class = union(enum) {
    unicode: []const URange,
    bytes: []const BRange,

    /// Whether the class has no members, so it can never match.
    pub fn isEmpty(self: Class) bool {
        return switch (self) {
            inline else => |rs| rs.len == 0,
        };
    }

    /// Whether every member encodes as valid UTF-8. A byte class is UTF-8 only
    /// if all its bytes are ASCII.
    pub fn isUtf8(self: Class) bool {
        return switch (self) {
            .unicode => true,
            .bytes => |rs| rs.len == 0 or rs[rs.len - 1].end <= 0x7F,
        };
    }

    /// The fewest bytes one member can take. Returns null for an empty class.
    pub fn minimumLen(self: Class) ?usize {
        return switch (self) {
            .unicode => |rs| if (rs.len == 0) null else utf8Len(rs[0].start),
            .bytes => |rs| if (rs.len == 0) null else 1,
        };
    }

    /// The most bytes one member can take. Returns null for an empty class.
    pub fn maximumLen(self: Class) ?usize {
        return switch (self) {
            .unicode => |rs| if (rs.len == 0) null else utf8Len(rs[rs.len - 1].end),
            .bytes => |rs| if (rs.len == 0) null else 1,
        };
    }
};

/// The number of bytes needed to encode `c` as UTF-8.
pub fn utf8Len(c: u21) usize {
    return if (c < 0x80) 1 else if (c < 0x800) 2 else if (c < 0x10000) 3 else 4;
}

/// A sub-expression repeated between `min` and `max` times.
pub const Repetition = struct {
    min: u32,
    /// null means unbounded.
    max: ?u32,
    greedy: bool,
    sub: *const Hir,
};

/// A capture group around a sub-expression.
pub const Capture = struct {
    /// Index of the group; the implicit whole-match group is 0, so
    /// explicit groups start at 1.
    index: u32,
    name: ?[]const u8,
    sub: *const Hir,
};

/// The kinds of HIR node.
pub const Kind = union(enum) {
    empty,
    literal: []const u8,
    class: Class,
    look: Look,
    repetition: Repetition,
    capture: Capture,
    concat: []const Hir,
    alternation: []const Hir,
};

/// Facts about an expression, computed when it is built. The NFA compiler and
/// the meta strategy read them to pick fast paths.
pub const Properties = struct {
    /// Shortest match in bytes; null if the expression can never match.
    minimum_len: ?usize = 0,
    /// Longest match in bytes; null if unbounded (or never matches).
    maximum_len: ?usize = 0,
    look_set: LookSet = .empty,
    /// Assertions that every match must satisfy at its start.
    look_set_prefix: LookSet = .empty,
    look_set_suffix: LookSet = .empty,
    /// Assertions that may apply at a match's start.
    look_set_prefix_any: LookSet = .empty,
    look_set_suffix_any: LookSet = .empty,
    /// Every match is valid UTF-8.
    utf8: bool = true,
    explicit_captures_len: usize = 0,
    /// Number of groups that participate in every match, if fixed.
    static_explicit_captures_len: ?usize = 0,
    literal: bool = false,
    alternation_literal: bool = false,
};

/// One HIR node and its properties. Build it only through the constructors
/// below.
pub const Hir = struct {
    kind: Kind,
    props: Properties,

    /// An expression that matches the empty string.
    pub fn empty() Hir {
        return .{ .kind = .empty, .props = .{} };
    }

    /// An expression that never matches (an empty class).
    pub fn fail() Hir {
        const c: Class = .{ .bytes = &.{} };
        return .{ .kind = .{ .class = c }, .props = classProps(c) };
    }

    /// Whether this expression can never match.
    pub fn isFail(self: Hir) bool {
        return self.kind == .class and self.kind.class.isEmpty();
    }

    /// A literal byte string. The slice is not copied. An empty string becomes
    /// `empty`.
    pub fn literal(bytes: []const u8) Hir {
        if (bytes.len == 0) return empty();
        return .{ .kind = .{ .literal = bytes }, .props = .{
            .minimum_len = bytes.len,
            .maximum_len = bytes.len,
            .utf8 = std.unicode.utf8ValidateSlice(bytes),
            .literal = true,
            .alternation_literal = true,
        } };
    }

    /// A class; becomes `fail` when empty and a literal when it has one
    /// element.
    pub fn class(arena: Allocator, c: Class) Allocator.Error!Hir {
        if (c.isEmpty()) return fail();
        if (try classLiteral(arena, c)) |bytes| return literal(bytes);
        return .{ .kind = .{ .class = c }, .props = classProps(c) };
    }

    /// A zero-width assertion.
    pub fn look(l: Look) Hir {
        const s = LookSet.singleton(l);
        return .{ .kind = .{ .look = l }, .props = .{
            .look_set = s,
            .look_set_prefix = s,
            .look_set_suffix = s,
            .look_set_prefix_any = s,
            .look_set_suffix_any = s,
        } };
    }

    /// A repetition. It simplifies `{0}` to `empty` and `{1}` to the
    /// sub-expression, and caps repeats of an empty-only sub-expression at one.
    pub fn repetition(arena: Allocator, rep_in: Repetition) Allocator.Error!Hir {
        var rep = rep_in;
        // A sub-expression that only matches the empty string need not repeat.
        if (rep.sub.props.maximum_len == @as(?usize, 0)) {
            rep.min = @min(rep.min, 1);
            rep.max = if (rep.max) |m| @min(m, 1) else 1;
        }
        if (rep.min == 0 and rep.max == @as(?u32, 0)) return empty();
        if (rep.min == 1 and rep.max == @as(?u32, 1)) return rep.sub.*;
        _ = arena;
        const p = rep.sub.props;
        var props: Properties = .{
            .minimum_len = if (p.minimum_len) |m| std.math.mul(usize, m, rep.min) catch std.math.maxInt(usize) else null,
            .maximum_len = blk: {
                const rmax = rep.max orelse break :blk null;
                const cmax = p.maximum_len orelse break :blk null;
                break :blk std.math.mul(usize, cmax, rmax) catch null;
            },
            .look_set = p.look_set,
            .look_set_prefix_any = p.look_set_prefix_any,
            .look_set_suffix_any = p.look_set_suffix_any,
            .utf8 = p.utf8,
            .explicit_captures_len = p.explicit_captures_len,
            .static_explicit_captures_len = p.static_explicit_captures_len,
        };
        if (rep.min > 0) {
            props.look_set_prefix = p.look_set_prefix;
            props.look_set_suffix = p.look_set_suffix;
        }
        if (rep.min == 0) {
            if (props.static_explicit_captures_len) |n| {
                if (n > 0) props.static_explicit_captures_len = if (rep.max == @as(?u32, 0)) 0 else null;
            }
        }
        return .{ .kind = .{ .repetition = rep }, .props = props };
    }

    /// A capture group. It inherits the properties of the sub-expression.
    pub fn capture(cap: Capture) Hir {
        var props = cap.sub.props;
        props.explicit_captures_len +|= 1;
        if (props.static_explicit_captures_len) |n| props.static_explicit_captures_len = n +| 1;
        props.literal = false;
        props.alternation_literal = false;
        return .{ .kind = .{ .capture = cap }, .props = props };
    }

    /// Flattens nested concatenations, merges adjacent literals and drops
    /// empty expressions.
    pub fn concat(arena: Allocator, subs: []const Hir) Allocator.Error!Hir {
        var out: std.ArrayList(Hir) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        for (subs) |sub| {
            switch (sub.kind) {
                .literal => |b| try lit.appendSlice(arena, b),
                .concat => |subs2| for (subs2) |sub2| switch (sub2.kind) {
                    .literal => |b| try lit.appendSlice(arena, b),
                    else => {
                        try flushLiteral(arena, &out, &lit);
                        try out.append(arena, sub2);
                    },
                },
                .empty => {},
                else => {
                    try flushLiteral(arena, &out, &lit);
                    try out.append(arena, sub);
                },
            }
        }
        try flushLiteral(arena, &out, &lit);
        if (out.items.len == 0) return empty();
        if (out.items.len == 1) return out.items[0];
        const items = try out.toOwnedSlice(arena);
        return .{ .kind = .{ .concat = items }, .props = concatProps(items) };
    }

    fn flushLiteral(arena: Allocator, out: *std.ArrayList(Hir), lit: *std.ArrayList(u8)) Allocator.Error!void {
        if (lit.items.len == 0) return;
        try out.append(arena, literal(try lit.toOwnedSlice(arena)));
    }

    /// Flattens nested alternations, turns alternations of single chars or
    /// classes into one class, and factors out a common prefix.
    pub fn alternation(arena: Allocator, subs: []const Hir) Allocator.Error!Hir {
        var out: std.ArrayList(Hir) = .empty;
        for (subs) |sub| switch (sub.kind) {
            .alternation => |subs2| try out.appendSlice(arena, subs2),
            else => try out.append(arena, sub),
        };
        if (out.items.len == 0) return fail();
        if (out.items.len == 1) return out.items[0];
        if (try singletonChars(arena, out.items)) |c| return class(arena, c);
        if (try singletonBytes(arena, out.items)) |c| return class(arena, c);
        if (try classChars(arena, out.items)) |c| return class(arena, c);
        if (try classBytes(arena, out.items)) |c| return class(arena, c);
        if (try liftCommonPrefix(arena, out.items)) |h| return h;
        const items = try out.toOwnedSlice(arena);
        return .{ .kind = .{ .alternation = items }, .props = unionProps(items) };
    }

    /// Structural equality.
    pub fn eql(a: Hir, b: Hir) bool {
        if (@as(std.meta.Tag(Kind), a.kind) != @as(std.meta.Tag(Kind), b.kind)) return false;
        return switch (a.kind) {
            .empty => true,
            .literal => |x| std.mem.eql(u8, x, b.kind.literal),
            .class => |x| switch (x) {
                .unicode => |r| b.kind.class == .unicode and std.mem.eql(u8, std.mem.sliceAsBytes(r), std.mem.sliceAsBytes(b.kind.class.unicode)),
                .bytes => |r| b.kind.class == .bytes and std.mem.eql(u8, std.mem.sliceAsBytes(r), std.mem.sliceAsBytes(b.kind.class.bytes)),
            },
            .look => |x| x == b.kind.look,
            .repetition => |x| x.min == b.kind.repetition.min and x.max == b.kind.repetition.max and x.greedy == b.kind.repetition.greedy and eql(x.sub.*, b.kind.repetition.sub.*),
            .capture => |x| x.index == b.kind.capture.index and eql(x.sub.*, b.kind.capture.sub.*),
            .concat => |x| sliceEql(x, b.kind.concat),
            .alternation => |x| sliceEql(x, b.kind.alternation),
        };
    }

    fn sliceEql(a: []const Hir, b: []const Hir) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!eql(x, y)) return false;
        return true;
    }
};

fn classProps(c: Class) Properties {
    return .{ .minimum_len = c.minimumLen(), .maximum_len = c.maximumLen(), .utf8 = c.isUtf8() };
}

/// The bytes of a class with exactly one element.
fn classLiteral(arena: Allocator, c: Class) Allocator.Error!?[]const u8 {
    switch (c) {
        .unicode => |rs| {
            if (rs.len != 1 or rs[0].start != rs[0].end) return null;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(rs[0].start, &buf) catch return null;
            return try arena.dupe(u8, buf[0..n]);
        },
        .bytes => |rs| {
            if (rs.len != 1 or rs[0].start != rs[0].end) return null;
            return try arena.dupe(u8, &.{rs[0].start});
        },
    }
}

fn concatProps(subs: []const Hir) Properties {
    var props: Properties = .{ .literal = true, .alternation_literal = true };
    for (subs) |x| {
        const p = x.props;
        props.look_set = props.look_set.unionWith(p.look_set);
        props.utf8 = props.utf8 and p.utf8;
        props.explicit_captures_len +|= p.explicit_captures_len;
        props.static_explicit_captures_len = if (p.static_explicit_captures_len != null and props.static_explicit_captures_len != null)
            p.static_explicit_captures_len.? +| props.static_explicit_captures_len.?
        else
            null;
        props.literal = props.literal and p.literal;
        props.alternation_literal = props.alternation_literal and p.alternation_literal;
        if (props.minimum_len) |m| props.minimum_len = if (p.minimum_len) |l| m +| l else null;
        if (props.maximum_len) |m| props.maximum_len = if (p.maximum_len) |l| (std.math.add(usize, m, l) catch null) else null;
    }
    for (subs) |x| {
        props.look_set_prefix = props.look_set_prefix.unionWith(x.props.look_set_prefix);
        props.look_set_prefix_any = props.look_set_prefix_any.unionWith(x.props.look_set_prefix_any);
        if ((x.props.maximum_len orelse 1) > 0) break;
    }
    var i = subs.len;
    while (i > 0) {
        i -= 1;
        const x = subs[i];
        props.look_set_suffix = props.look_set_suffix.unionWith(x.props.look_set_suffix);
        props.look_set_suffix_any = props.look_set_suffix_any.unionWith(x.props.look_set_suffix_any);
        if ((x.props.maximum_len orelse 1) > 0) break;
    }
    return props;
}

fn unionProps(subs: []const Hir) Properties {
    const fix: LookSet = if (subs.len == 0) .empty else .full;
    var props: Properties = .{
        .minimum_len = null,
        .maximum_len = null,
        .look_set_prefix = fix,
        .look_set_suffix = fix,
        .static_explicit_captures_len = if (subs.len > 0) subs[0].props.static_explicit_captures_len else null,
        .alternation_literal = true,
    };
    var min_poisoned = false;
    var max_poisoned = false;
    for (subs) |x| {
        const p = x.props;
        props.look_set = props.look_set.unionWith(p.look_set);
        props.look_set_prefix = props.look_set_prefix.intersect(p.look_set_prefix);
        props.look_set_suffix = props.look_set_suffix.intersect(p.look_set_suffix);
        props.look_set_prefix_any = props.look_set_prefix_any.unionWith(p.look_set_prefix_any);
        props.look_set_suffix_any = props.look_set_suffix_any.unionWith(p.look_set_suffix_any);
        props.utf8 = props.utf8 and p.utf8;
        props.explicit_captures_len +|= p.explicit_captures_len;
        if (props.static_explicit_captures_len != p.static_explicit_captures_len) props.static_explicit_captures_len = null;
        props.alternation_literal = props.alternation_literal and p.literal;
        if (!min_poisoned) {
            if (p.minimum_len) |xmin| {
                if (props.minimum_len == null or xmin < props.minimum_len.?) props.minimum_len = xmin;
            } else {
                props.minimum_len = null;
                min_poisoned = true;
            }
        }
        if (!max_poisoned) {
            if (p.maximum_len) |xmax| {
                if (props.maximum_len == null or xmax > props.maximum_len.?) props.maximum_len = xmax;
            } else {
                props.maximum_len = null;
                max_poisoned = true;
            }
        }
    }
    return props;
}

fn singletonChars(arena: Allocator, hirs: []const Hir) Allocator.Error!?Class {
    var rs: std.ArrayList(URange) = .empty;
    for (hirs) |h| {
        if (h.kind != .literal) return null;
        const b = h.kind.literal;
        const len = std.unicode.utf8ByteSequenceLength(b[0]) catch return null;
        if (len != b.len) return null;
        const c = std.unicode.utf8Decode(b) catch return null;
        try rs.append(arena, .{ .start = c, .end = c });
    }
    return .{ .unicode = try canonical(u21, arena, rs.items) };
}

fn singletonBytes(arena: Allocator, hirs: []const Hir) Allocator.Error!?Class {
    var rs: std.ArrayList(BRange) = .empty;
    for (hirs) |h| {
        if (h.kind != .literal or h.kind.literal.len != 1) return null;
        const c = h.kind.literal[0];
        try rs.append(arena, .{ .start = c, .end = c });
    }
    return .{ .bytes = try canonical(u8, arena, rs.items) };
}

fn classChars(arena: Allocator, hirs: []const Hir) Allocator.Error!?Class {
    var rs: std.ArrayList(URange) = .empty;
    for (hirs) |h| {
        if (h.kind != .class) return null;
        switch (h.kind.class) {
            .unicode => |x| try rs.appendSlice(arena, x),
            .bytes => |x| {
                if (!h.kind.class.isUtf8()) return null;
                for (x) |r| try rs.append(arena, .{ .start = r.start, .end = r.end });
            },
        }
    }
    return .{ .unicode = try canonical(u21, arena, rs.items) };
}

fn classBytes(arena: Allocator, hirs: []const Hir) Allocator.Error!?Class {
    var rs: std.ArrayList(BRange) = .empty;
    for (hirs) |h| {
        if (h.kind != .class) return null;
        switch (h.kind.class) {
            .bytes => |x| try rs.appendSlice(arena, x),
            .unicode => |x| {
                if (x.len > 0 and x[x.len - 1].end > 0x7F) return null;
                for (x) |r| try rs.append(arena, .{ .start = @intCast(r.start), .end = @intCast(r.end) });
            },
        }
    }
    return .{ .bytes = try canonical(u8, arena, rs.items) };
}

fn canonical(comptime T: type, arena: Allocator, rs: []const interval.Range(T)) Allocator.Error![]const interval.Range(T) {
    var set = try interval.IntervalSet(T).fromSlice(arena, rs);
    return set.ranges.toOwnedSlice(arena);
}

/// `ab|ac` → `a(?:b|c)`, when every branch is a concat sharing a prefix of
/// literals, classes or assertions.
fn liftCommonPrefix(arena: Allocator, hirs: []const Hir) Allocator.Error!?Hir {
    if (hirs.len <= 1) return null;
    if (hirs[0].kind != .concat) return null;
    var prefix = hirs[0].kind.concat;
    if (prefix.len == 0) return null;
    for (hirs[1..]) |h| {
        if (h.kind != .concat) return null;
        const xs = h.kind.concat;
        var n: usize = 0;
        while (n < prefix.len and n < xs.len) : (n += 1) {
            const k = prefix[n].kind;
            if (!(k == .literal or k == .class or k == .look)) break;
            if (!Hir.eql(prefix[n], xs[n])) break;
        }
        prefix = prefix[0..n];
        if (prefix.len == 0) return null;
    }
    const len = prefix.len;
    var suffixes: std.ArrayList(Hir) = .empty;
    for (hirs) |h| try suffixes.append(arena, try Hir.concat(arena, h.kind.concat[len..]));
    var parts: std.ArrayList(Hir) = .empty;
    try parts.appendSlice(arena, prefix);
    try parts.append(arena, try Hir.alternation(arena, suffixes.items));
    return try Hir.concat(arena, parts.items);
}

/// Allocate a copy of `h` in the arena, for use as a child.
pub fn boxed(arena: Allocator, h: Hir) Allocator.Error!*const Hir {
    const p = try arena.create(Hir);
    p.* = h;
    return p;
}

const testing = std.testing;

test "smart constructors simplify" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const c = try Hir.concat(a, &.{ Hir.literal("a"), Hir.empty(), Hir.literal("bc") });
    try testing.expectEqualStrings("abc", c.kind.literal);

    const alt = try Hir.alternation(a, &.{ Hir.literal("a"), Hir.literal("b") });
    try testing.expect(alt.kind == .class);
    try testing.expectEqual(@as(usize, 1), alt.kind.class.unicode.len);

    const x = try Hir.concat(a, &.{ Hir.literal("ab"), Hir.look(.end) });
    const y = try Hir.concat(a, &.{ Hir.literal("ab"), Hir.look(.start) });
    const lifted = try Hir.alternation(a, &.{ x, y });
    try testing.expect(lifted.kind == .concat);
    try testing.expectEqualStrings("ab", lifted.kind.concat[0].kind.literal);

    const one = try Hir.class(a, .{ .unicode = &.{.{ .start = 'z', .end = 'z' }} });
    try testing.expectEqualStrings("z", one.kind.literal);
    try testing.expect((try Hir.class(a, .{ .unicode = &.{} })).isFail());

    const sub = try boxed(a, Hir.literal("ab"));
    const rep = try Hir.repetition(a, .{ .min = 2, .max = 3, .greedy = true, .sub = sub });
    try testing.expectEqual(@as(?usize, 4), rep.props.minimum_len);
    try testing.expectEqual(@as(?usize, 6), rep.props.maximum_len);
}
