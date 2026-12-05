//! AST → HIR.
//!
//! Resolves flags, expands Unicode and Perl classes, applies case folding
//! and checks that the result cannot match invalid UTF-8 when `utf8` is on.
//!
//! Follows `regex-syntax::hir::translate` (MIT/Apache-2.0). Recursion depth
//! is bounded by the parser's nest limit.

const std = @import("std");
const ast = @import("ast.zig");
const hir_mod = @import("hir.zig");
const interval = @import("interval.zig");
const err_mod = @import("error.zig");
const unicode = @import("../unicode/unicode.zig");

const Allocator = std.mem.Allocator;
const Hir = hir_mod.Hir;
const Span = ast.Span;
const ErrorKind = err_mod.ErrorKind;
const Diagnostic = err_mod.Diagnostic;
const UClass = interval.IntervalSet(u21);
const BClass = interval.IntervalSet(u8);

/// Options for the translator. The flag fields are the defaults before inline
/// flags apply.
pub const Config = struct {
    /// When true, the translated regex may only match valid UTF-8, and
    /// patterns that could match invalid UTF-8 are errors.
    utf8: bool = true,
    /// The byte that `(?m:^)`, `(?m:$)` and `.` treat as a line end.
    line_terminator: u8 = '\n',
    case_insensitive: bool = false,
    multi_line: bool = false,
    dot_matches_new_line: bool = false,
    swap_greed: bool = false,
    unicode: bool = true,
    crlf: bool = false,
};

/// The errors `translate` can return. `Syntax` means a bad pattern; `diag` has
/// the details.
pub const Error = error{ Syntax, OutOfMemory };

/// Turns `tree` into HIR. All nodes are allocated in `arena`. On a syntax
/// error, `diag` (if given) says what and where.
pub fn translate(arena: Allocator, pattern: []const u8, tree: ast.Ast, config: Config, diag: ?*Diagnostic) Error!Hir {
    _ = pattern;
    var t: Translator = .{
        .arena = arena,
        .config = config,
        .flags = .{
            .case_insensitive = config.case_insensitive,
            .multi_line = config.multi_line,
            .dot_matches_new_line = config.dot_matches_new_line,
            .swap_greed = config.swap_greed,
            .unicode = config.unicode,
            .crlf = config.crlf,
        },
        .diag = diag,
    };
    return t.expr(tree);
}

const Flags = struct {
    case_insensitive: bool,
    multi_line: bool,
    dot_matches_new_line: bool,
    swap_greed: bool,
    unicode: bool,
    crlf: bool,

    fn apply(self: Flags, f: ast.Flags) Flags {
        var out = self;
        var enable = true;
        for (f.items) |item| {
            const flag = item.flag orelse {
                enable = false;
                continue;
            };
            switch (flag) {
                .case_insensitive => out.case_insensitive = enable,
                .multi_line => out.multi_line = enable,
                .dot_matches_new_line => out.dot_matches_new_line = enable,
                .swap_greed => out.swap_greed = enable,
                .unicode => out.unicode = enable,
                .crlf => out.crlf = enable,
                .ignore_whitespace => {},
            }
        }
        return out;
    }
};

const Translator = struct {
    arena: Allocator,
    config: Config,
    flags: Flags,
    diag: ?*Diagnostic,

    fn fail(self: *Translator, span: Span, kind: ErrorKind) Error {
        if (self.diag) |d| d.* = .{ .kind = kind, .span = span };
        return error.Syntax;
    }

    fn expr(self: *Translator, node: ast.Ast) Error!Hir {
        switch (node) {
            .empty => return Hir.empty(),
            .flags => |f| {
                self.flags = self.flags.apply(f.flags);
                return Hir.empty();
            },
            .literal => |lit| return self.literal(lit),
            .dot => |span| return self.dot(span),
            .assertion => |a| return Hir.look(self.assertion(a.kind)),
            .class_perl => |p| {
                if (self.flags.unicode) {
                    var cls = try self.perlUnicode(p);
                    return self.uclassHir(&cls);
                }
                var cls = try self.perlBytes(p);
                return self.bclassHir(&cls);
            },
            .class_unicode => |u| {
                var cls = try self.unicodeClass(u);
                return self.uclassHir(&cls);
            },
            .class_bracketed => |b| {
                if (self.flags.unicode) {
                    var cls: UClass = .{};
                    try self.setUnicode(&cls, b.kind);
                    try self.unicodeFoldAndNegate(b.span, b.negated, &cls);
                    return self.uclassHir(&cls);
                }
                var cls: BClass = .{};
                try self.setBytes(&cls, b.kind);
                try self.bytesFoldAndNegate(b.span, b.negated, &cls);
                return self.bclassHir(&cls);
            },
            .repetition => |r| {
                const sub = try self.expr(r.ast);
                const min_max: struct { u32, ?u32 } = switch (r.kind) {
                    .zero_or_one => .{ 0, 1 },
                    .zero_or_more => .{ 0, null },
                    .one_or_more => .{ 1, null },
                    .exactly => |n| .{ n, n },
                    .at_least => |n| .{ n, null },
                    .bounded => |b| .{ b.min, b.max },
                };
                const greedy = if (self.flags.swap_greed) !r.greedy else r.greedy;
                return Hir.repetition(self.arena, .{
                    .min = min_max[0],
                    .max = min_max[1],
                    .greedy = greedy,
                    .sub = try hir_mod.boxed(self.arena, sub),
                });
            },
            .group => |g| {
                const old = self.flags;
                if (g.flags()) |f| self.flags = self.flags.apply(f);
                const sub = try self.expr(g.ast);
                self.flags = old;
                return switch (g.kind) {
                    .capture_index => |i| Hir.capture(.{ .index = i, .name = null, .sub = try hir_mod.boxed(self.arena, sub) }),
                    .capture_name => |n| Hir.capture(.{ .index = n.name.index, .name = n.name.name, .sub = try hir_mod.boxed(self.arena, sub) }),
                    .non_capturing => sub,
                };
            },
            .concat => |c| {
                const subs = try self.arena.alloc(Hir, c.asts.len);
                for (c.asts, subs) |a, *s| s.* = try self.expr(a);
                return Hir.concat(self.arena, subs);
            },
            .alternation => |alt| {
                const subs = try self.arena.alloc(Hir, alt.asts.len);
                for (alt.asts, subs) |a, *s| s.* = try self.expr(a);
                return Hir.alternation(self.arena, subs);
            },
        }
    }

    const Scalar = union(enum) { char: u21, byte: u8 };

    fn literalToScalar(self: *Translator, lit: ast.Literal) Error!Scalar {
        if (self.flags.unicode) return .{ .char = lit.c };
        const b = lit.byte() orelse return .{ .char = lit.c };
        if (b <= 0x7F) return .{ .char = b };
        if (self.config.utf8) return self.fail(lit.span, .invalid_utf8);
        return .{ .byte = b };
    }

    fn literal(self: *Translator, lit: ast.Literal) Error!Hir {
        switch (try self.literalToScalar(lit)) {
            .byte => |b| return Hir.literal(try self.arena.dupe(u8, &.{b})),
            .char => |c| {
                if (try self.caseFoldChar(c)) |h| return h;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch unreachable;
                return Hir.literal(try self.arena.dupe(u8, buf[0..n]));
            },
        }
    }

    fn caseFoldChar(self: *Translator, c: u21) Error!?Hir {
        if (!self.flags.case_insensitive) return null;
        if (self.flags.unicode) {
            var cls: UClass = .{};
            try cls.ranges.append(self.arena, .{ .start = c, .end = c });
            try caseFoldUnicode(self.arena, &cls);
            if (cls.ranges.items.len == 1 and cls.ranges.items[0].start == cls.ranges.items[0].end) return null;
            return try self.uclassHir(&cls);
        }
        if (!std.ascii.isAlphabetic(std.math.cast(u8, c) orelse return null)) return null;
        var cls: BClass = .{};
        const b: u8 = @intCast(c);
        try cls.ranges.append(self.arena, .{ .start = b, .end = b });
        try caseFoldBytes(self.arena, &cls);
        return try self.bclassHir(&cls);
    }

    fn dot(self: *Translator, span: Span) Error!Hir {
        const lt = self.config.line_terminator;
        const f = self.flags;
        if (self.config.utf8 and (!f.unicode or lt >= 0x80)) return self.fail(span, .invalid_utf8);
        if (f.dot_matches_new_line) {
            if (f.unicode) return self.uclassHir(&try uset(self.arena, &.{.{ .start = 0, .end = 0x10FFFF }}));
            return self.bclassHir(&try bset(self.arena, &.{.{ .start = 0, .end = 0xFF }}));
        }
        if (f.unicode) {
            if (f.crlf) return self.uclassHir(&try uset(self.arena, &.{ .{ .start = 0, .end = 9 }, .{ .start = 0xB, .end = 0xC }, .{ .start = 0xE, .end = 0x10FFFF } }));
            if (lt >= 0x80) return self.fail(span, .invalid_line_terminator);
            var cls = try uset(self.arena, &.{.{ .start = lt, .end = lt }});
            try cls.negate(self.arena);
            return self.uclassHir(&cls);
        }
        if (f.crlf) return self.bclassHir(&try bset(self.arena, &.{ .{ .start = 0, .end = 9 }, .{ .start = 0xB, .end = 0xC }, .{ .start = 0xE, .end = 0xFF } }));
        var cls = try bset(self.arena, &.{.{ .start = lt, .end = lt }});
        try cls.negate(self.arena);
        return self.bclassHir(&cls);
    }

    fn assertion(self: *Translator, kind: ast.AssertionKind) hir_mod.Look {
        const u = self.flags.unicode;
        return switch (kind) {
            .start_line => if (self.flags.multi_line) (if (self.flags.crlf) .start_crlf else .start_lf) else .start,
            .end_line => if (self.flags.multi_line) (if (self.flags.crlf) .end_crlf else .end_lf) else .end,
            .start_text => .start,
            .end_text => .end,
            .word_boundary => if (u) .word_unicode else .word_ascii,
            .not_word_boundary => if (u) .word_unicode_negate else .word_ascii_negate,
            .word_boundary_start, .word_boundary_start_angle => if (u) .word_start_unicode else .word_start_ascii,
            .word_boundary_end, .word_boundary_end_angle => if (u) .word_end_unicode else .word_end_ascii,
            .word_boundary_start_half => if (u) .word_start_half_unicode else .word_start_half_ascii,
            .word_boundary_end_half => if (u) .word_end_half_unicode else .word_end_half_ascii,
        };
    }

    fn uclassHir(self: *Translator, cls: *const UClass) Error!Hir {
        return Hir.class(self.arena, .{ .unicode = cls.ranges.items });
    }

    fn bclassHir(self: *Translator, cls: *const BClass) Error!Hir {
        return Hir.class(self.arena, .{ .bytes = cls.ranges.items });
    }

    // ---- classes -------------------------------------------------------

    fn unicodeClass(self: *Translator, u: ast.ClassUnicode) Error!UClass {
        if (!self.flags.unicode) return self.fail(u.span, .unicode_not_allowed);
        var letter: [4]u8 = undefined;
        const result = switch (u.kind) {
            .one_letter => |c| blk: {
                const n = std.unicode.utf8Encode(c, &letter) catch unreachable;
                break :blk unicode.lookupProperty(letter[0..n], null);
            },
            .named => |name| unicode.lookupProperty(name, null),
            .named_value => |nv| unicode.lookupProperty(nv.name, nv.value),
        };
        const ranges = result catch |e| return self.fail(u.span, switch (e) {
            error.PropertyNotFound => .unicode_property_not_found,
            error.PropertyValueNotFound => .unicode_property_value_not_found,
        });
        var cls: UClass = .{};
        try cls.ranges.ensureTotalCapacity(self.arena, ranges.len);
        for (ranges) |r| cls.ranges.appendAssumeCapacity(.{ .start = r.start, .end = r.end });
        try self.unicodeFoldAndNegate(u.span, u.isNegated(), &cls);
        return cls;
    }

    fn perlUnicode(self: *Translator, p: ast.ClassPerl) Error!UClass {
        const ranges = switch (p.kind) {
            .digit => unicode.perl_digit,
            .space => unicode.perl_space,
            .word => unicode.perl_word,
        };
        var cls: UClass = .{};
        try cls.ranges.ensureTotalCapacity(self.arena, ranges.len);
        for (ranges) |r| cls.ranges.appendAssumeCapacity(.{ .start = r.start, .end = r.end });
        if (p.negated) try cls.negate(self.arena);
        return cls;
    }

    fn perlBytes(self: *Translator, p: ast.ClassPerl) Error!BClass {
        var cls = try bset(self.arena, asciiClass(switch (p.kind) {
            .digit => .digit,
            .space => .space,
            .word => .word,
        }));
        if (p.negated) try cls.negate(self.arena);
        if (self.config.utf8 and !cls.isAscii()) return self.fail(p.span, .invalid_utf8);
        return cls;
    }

    fn unicodeFoldAndNegate(self: *Translator, span: Span, negated: bool, cls: *UClass) Error!void {
        _ = span;
        if (self.flags.case_insensitive) try caseFoldUnicode(self.arena, cls);
        if (negated) try cls.negate(self.arena);
    }

    fn bytesFoldAndNegate(self: *Translator, span: Span, negated: bool, cls: *BClass) Error!void {
        if (self.flags.case_insensitive) try caseFoldBytes(self.arena, cls);
        if (negated) try cls.negate(self.arena);
        if (self.config.utf8 and !cls.isAscii()) return self.fail(span, .invalid_utf8);
    }

    fn classLiteralByte(self: *Translator, lit: ast.Literal) Error!u8 {
        return switch (try self.literalToScalar(lit)) {
            .byte => |b| b,
            .char => |c| if (c < 0x80) @intCast(c) else self.fail(lit.span, .unicode_not_allowed),
        };
    }

    /// Adds the members of `set` to `out`.
    fn setUnicode(self: *Translator, out: *UClass, set: ast.ClassSet) Error!void {
        switch (set) {
            .item => |item| {
                try self.itemUnicode(out, item);
                out.canonicalize();
            },
            .binary_op => |op| {
                var lhs: UClass = .{};
                var rhs: UClass = .{};
                try self.setUnicode(&lhs, op.lhs);
                try self.setUnicode(&rhs, op.rhs);
                if (self.flags.case_insensitive) {
                    try caseFoldUnicode(self.arena, &rhs);
                    try caseFoldUnicode(self.arena, &lhs);
                }
                switch (op.kind) {
                    .intersection => try lhs.intersect(self.arena, &rhs),
                    .difference => try lhs.difference(self.arena, &rhs),
                    .symmetric_difference => try lhs.symmetricDifference(self.arena, &rhs),
                }
                try out.unionWith(self.arena, &lhs);
            },
        }
    }

    fn itemUnicode(self: *Translator, out: *UClass, item: ast.ClassSetItem) Error!void {
        switch (item) {
            .empty => {},
            .literal => |l| try out.ranges.append(self.arena, .{ .start = l.c, .end = l.c }),
            .range => |r| try out.ranges.append(self.arena, .{ .start = r.start.c, .end = r.end.c }),
            .ascii => |a| {
                const rs = asciiClass(a.kind);
                var cls: UClass = .{};
                for (rs) |r| try cls.ranges.append(self.arena, .{ .start = r.start, .end = r.end });
                try self.unicodeFoldAndNegate(a.span, a.negated, &cls);
                try out.unionWith(self.arena, &cls);
            },
            .unicode => |u| {
                var cls = try self.unicodeClass(u);
                try out.unionWith(self.arena, &cls);
            },
            .perl => |p| {
                var cls = try self.perlUnicode(p);
                try out.unionWith(self.arena, &cls);
            },
            .bracketed => |b| {
                var cls: UClass = .{};
                try self.setUnicode(&cls, b.kind);
                try self.unicodeFoldAndNegate(b.span, b.negated, &cls);
                try out.unionWith(self.arena, &cls);
            },
            .@"union" => |u| for (u.items) |sub| try self.itemUnicode(out, sub),
        }
    }

    fn setBytes(self: *Translator, out: *BClass, set: ast.ClassSet) Error!void {
        switch (set) {
            .item => |item| {
                try self.itemBytes(out, item);
                out.canonicalize();
            },
            .binary_op => |op| {
                var lhs: BClass = .{};
                var rhs: BClass = .{};
                try self.setBytes(&lhs, op.lhs);
                try self.setBytes(&rhs, op.rhs);
                if (self.flags.case_insensitive) {
                    try caseFoldBytes(self.arena, &rhs);
                    try caseFoldBytes(self.arena, &lhs);
                }
                switch (op.kind) {
                    .intersection => try lhs.intersect(self.arena, &rhs),
                    .difference => try lhs.difference(self.arena, &rhs),
                    .symmetric_difference => try lhs.symmetricDifference(self.arena, &rhs),
                }
                try out.unionWith(self.arena, &lhs);
            },
        }
    }

    fn itemBytes(self: *Translator, out: *BClass, item: ast.ClassSetItem) Error!void {
        switch (item) {
            .empty => {},
            .literal => |l| {
                const b = try self.classLiteralByte(l);
                try out.ranges.append(self.arena, .{ .start = b, .end = b });
            },
            .range => |r| {
                const s = try self.classLiteralByte(r.start);
                const e = try self.classLiteralByte(r.end);
                try out.ranges.append(self.arena, .{ .start = s, .end = e });
            },
            .ascii => |a| {
                var cls = try bset(self.arena, asciiClass(a.kind));
                try self.bytesFoldAndNegate(a.span, a.negated, &cls);
                try out.unionWith(self.arena, &cls);
            },
            .unicode => |u| return self.fail(u.span, .unicode_not_allowed),
            .perl => |p| {
                var cls = try self.perlBytes(p);
                try out.unionWith(self.arena, &cls);
            },
            .bracketed => |b| {
                var cls: BClass = .{};
                try self.setBytes(&cls, b.kind);
                try self.bytesFoldAndNegate(b.span, b.negated, &cls);
                try out.unionWith(self.arena, &cls);
            },
            .@"union" => |u| for (u.items) |sub| try self.itemBytes(out, sub),
        }
    }
};

fn uset(arena: Allocator, rs: []const UClass.R) Allocator.Error!UClass {
    return UClass.fromSlice(arena, rs);
}

fn bset(arena: Allocator, rs: []const BClass.R) Allocator.Error!BClass {
    return BClass.fromSlice(arena, rs);
}

/// Add every simple case fold of every member.
pub fn caseFoldUnicode(arena: Allocator, cls: *UClass) Allocator.Error!void {
    var extra: std.ArrayList(unicode.Range) = .empty;
    for (cls.ranges.items) |r| try unicode.addSimpleFoldRange(arena, r.start, r.end, &extra);
    for (extra.items) |r| try cls.ranges.append(arena, .{ .start = r.start, .end = r.end });
    cls.canonicalize();
}

/// ASCII-only case folding for byte classes.
pub fn caseFoldBytes(arena: Allocator, cls: *BClass) Allocator.Error!void {
    const n = cls.ranges.items.len;
    for (0..n) |i| {
        const r = cls.ranges.items[i];
        // Overlap with a-z adds the upper case range, and vice versa.
        const lo_a = @max(r.start, 'a');
        const hi_a = @min(r.end, 'z');
        if (lo_a <= hi_a) try cls.ranges.append(arena, .{ .start = lo_a - 32, .end = hi_a - 32 });
        const lo_A = @max(r.start, 'A');
        const hi_A = @min(r.end, 'Z');
        if (lo_A <= hi_A) try cls.ranges.append(arena, .{ .start = lo_A + 32, .end = hi_A + 32 });
    }
    cls.canonicalize();
}

/// The byte ranges of a POSIX class such as `[:alpha:]`. The slice is static,
/// so the caller must not free it.
pub fn asciiClass(kind: ast.ClassAsciiKind) []const BClass.R {
    const R = BClass.R;
    return switch (kind) {
        .alnum => &[_]R{ .{ .start = '0', .end = '9' }, .{ .start = 'A', .end = 'Z' }, .{ .start = 'a', .end = 'z' } },
        .alpha => &[_]R{ .{ .start = 'A', .end = 'Z' }, .{ .start = 'a', .end = 'z' } },
        .ascii => &[_]R{.{ .start = 0, .end = 0x7F }},
        .blank => &[_]R{ .{ .start = '\t', .end = '\t' }, .{ .start = ' ', .end = ' ' } },
        .cntrl => &[_]R{ .{ .start = 0, .end = 0x1F }, .{ .start = 0x7F, .end = 0x7F } },
        .digit => &[_]R{.{ .start = '0', .end = '9' }},
        .graph => &[_]R{.{ .start = '!', .end = '~' }},
        .lower => &[_]R{.{ .start = 'a', .end = 'z' }},
        .print => &[_]R{.{ .start = ' ', .end = '~' }},
        .punct => &[_]R{ .{ .start = '!', .end = '/' }, .{ .start = ':', .end = '@' }, .{ .start = '[', .end = '`' }, .{ .start = '{', .end = '~' } },
        .space => &[_]R{ .{ .start = '\t', .end = '\r' }, .{ .start = ' ', .end = ' ' } },
        .upper => &[_]R{.{ .start = 'A', .end = 'Z' }},
        .word => &[_]R{ .{ .start = '0', .end = '9' }, .{ .start = 'A', .end = 'Z' }, .{ .start = '_', .end = '_' }, .{ .start = 'a', .end = 'z' } },
        .xdigit => &[_]R{ .{ .start = '0', .end = '9' }, .{ .start = 'A', .end = 'F' }, .{ .start = 'a', .end = 'f' } },
    };
}
