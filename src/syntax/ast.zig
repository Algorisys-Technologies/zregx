//! Abstract syntax tree for a regex pattern.
//!
//! The AST mirrors the pattern text closely and keeps a source span on every
//! node, so errors can point at the exact bytes. Semantic work (flags, case
//! folding, Unicode classes) happens later, in the translator (`translate.zig`).
//!
//! All nodes live in an arena owned by the parser's caller.
//!
//! The shape follows `regex-syntax::ast` (MIT/Apache-2.0).

const std = @import("std");

/// A half-open byte range [start, end) in the pattern.
pub const Span = struct {
    start: usize,
    end: usize,

    pub fn splat(pos: usize) Span {
        return .{ .start = pos, .end = pos };
    }
};

pub const Ast = union(enum) {
    /// An empty regex: matches everywhere.
    empty: Span,
    /// A set of flags, e.g. `(?is)`, that applies to the rest of the group.
    flags: SetFlags,
    literal: Literal,
    /// `.`
    dot: Span,
    assertion: Assertion,
    class_unicode: ClassUnicode,
    class_perl: ClassPerl,
    class_bracketed: *ClassBracketed,
    repetition: *Repetition,
    group: *Group,
    alternation: *Alternation,
    concat: *Concat,

    pub fn span(self: Ast) Span {
        return switch (self) {
            .empty, .dot => |s| s,
            .flags => |f| f.span,
            .literal => |l| l.span,
            .assertion => |a| a.span,
            .class_unicode => |c| c.span,
            .class_perl => |c| c.span,
            .class_bracketed => |c| c.span,
            .repetition => |r| r.span,
            .group => |g| g.span,
            .alternation => |a| a.span,
            .concat => |c| c.span,
        };
    }
};

pub const Alternation = struct { span: Span, asts: []Ast };
pub const Concat = struct { span: Span, asts: []Ast };

pub const LiteralKind = union(enum) {
    /// The character appeared as-is.
    verbatim,
    /// An escaped meta character, e.g. `\*`.
    meta,
    /// An escaped non-meta character that needs no escape, e.g. `\%`.
    superfluous,
    /// `\x7F`: two hex digits. Only this form may denote a raw byte.
    hex_x,
    /// `\x{..}`, `\u....`, `\u{..}`, `\U........`, `\U{..}`.
    hex_other,
    /// `\a \f \t \n \r \v`.
    special,
};

pub const Literal = struct {
    span: Span,
    kind: LiteralKind,
    c: u21,

    /// The raw byte this literal denotes when Unicode mode is off. Only a
    /// fixed two-digit `\xNN` escape can name a byte above 0x7F.
    pub fn byte(self: Literal) ?u8 {
        if (self.kind == .hex_x and self.c <= 0xFF) return @intCast(self.c);
        return null;
    }
};

pub const AssertionKind = enum {
    start_line, // ^
    end_line, // $
    start_text, // \A
    end_text, // \z
    word_boundary, // \b
    not_word_boundary, // \B
    word_boundary_start, // \b{start}
    word_boundary_end, // \b{end}
    word_boundary_start_angle, // \<
    word_boundary_end_angle, // \>
    word_boundary_start_half, // \b{start-half}
    word_boundary_end_half, // \b{end-half}
};

pub const Assertion = struct { span: Span, kind: AssertionKind };

pub const ClassPerlKind = enum { digit, space, word };

pub const ClassPerl = struct { span: Span, kind: ClassPerlKind, negated: bool };

pub const ClassAsciiKind = enum {
    alnum,
    alpha,
    ascii,
    blank,
    cntrl,
    digit,
    graph,
    lower,
    print,
    punct,
    space,
    upper,
    word,
    xdigit,

    pub fn fromName(name: []const u8) ?ClassAsciiKind {
        const map = std.StaticStringMap(ClassAsciiKind).initComptime(.{
            .{ "alnum", .alnum }, .{ "alpha", .alpha },   .{ "ascii", .ascii },
            .{ "blank", .blank }, .{ "cntrl", .cntrl },   .{ "digit", .digit },
            .{ "graph", .graph }, .{ "lower", .lower },   .{ "print", .print },
            .{ "punct", .punct }, .{ "space", .space },   .{ "upper", .upper },
            .{ "word", .word },   .{ "xdigit", .xdigit },
        });
        return map.get(name);
    }
};

pub const ClassAscii = struct { span: Span, kind: ClassAsciiKind, negated: bool };

pub const ClassUnicodeKind = union(enum) {
    /// `\pL`
    one_letter: u21,
    /// `\p{Greek}`
    named: []const u8,
    /// `\p{sc=Greek}`, `\p{sc:Greek}`, `\p{sc!=Greek}`
    named_value: struct { negated_op: bool, name: []const u8, value: []const u8 },
};

pub const ClassUnicode = struct {
    span: Span,
    /// `\P` instead of `\p`.
    negated: bool,
    kind: ClassUnicodeKind,

    /// Negated by `\P` or by `!=`; both together cancel out.
    pub fn isNegated(self: ClassUnicode) bool {
        return switch (self.kind) {
            .named_value => |nv| self.negated != nv.negated_op,
            else => self.negated,
        };
    }
};

pub const ClassBracketed = struct {
    span: Span,
    negated: bool,
    kind: ClassSet,
};

pub const ClassSet = union(enum) {
    item: ClassSetItem,
    binary_op: *ClassSetBinaryOp,

    pub fn span(self: ClassSet) Span {
        return switch (self) {
            .item => |i| i.span(),
            .binary_op => |b| b.span,
        };
    }
};

pub const ClassSetItem = union(enum) {
    empty: Span,
    literal: Literal,
    range: ClassSetRange,
    ascii: ClassAscii,
    unicode: ClassUnicode,
    perl: ClassPerl,
    bracketed: *ClassBracketed,
    @"union": ClassSetUnion,

    pub fn span(self: ClassSetItem) Span {
        return switch (self) {
            .empty => |s| s,
            .literal => |l| l.span,
            .range => |r| r.span,
            .ascii => |a| a.span,
            .unicode => |u| u.span,
            .perl => |p| p.span,
            .bracketed => |b| b.span,
            .@"union" => |u| u.span,
        };
    }
};

pub const ClassSetRange = struct { span: Span, start: Literal, end: Literal };

pub const ClassSetUnion = struct { span: Span, items: []ClassSetItem };

pub const ClassSetBinaryOpKind = enum { intersection, difference, symmetric_difference };

pub const ClassSetBinaryOp = struct {
    span: Span,
    kind: ClassSetBinaryOpKind,
    lhs: ClassSet,
    rhs: ClassSet,
};

pub const RepetitionKind = union(enum) {
    zero_or_one,
    zero_or_more,
    one_or_more,
    exactly: u32,
    at_least: u32,
    bounded: struct { min: u32, max: u32 },
};

pub const Repetition = struct {
    span: Span,
    op_span: Span,
    kind: RepetitionKind,
    greedy: bool,
    ast: Ast,
};

pub const CaptureName = struct { span: Span, name: []const u8, index: u32 };

pub const GroupKind = union(enum) {
    capture_index: u32,
    capture_name: struct { starts_with_p: bool, name: CaptureName },
    non_capturing: Flags,
};

pub const Group = struct {
    span: Span,
    kind: GroupKind,
    ast: Ast,

    pub fn flags(self: *const Group) ?Flags {
        return switch (self.kind) {
            .non_capturing => |f| f,
            else => null,
        };
    }
};

pub const Flag = enum {
    case_insensitive, // i
    multi_line, // m
    dot_matches_new_line, // s
    swap_greed, // U
    unicode, // u
    crlf, // R
    ignore_whitespace, // x
};

pub const FlagsItem = struct {
    span: Span,
    /// null means the negation marker `-`.
    flag: ?Flag,
};

pub const Flags = struct {
    span: Span,
    items: []FlagsItem,

    /// Whether `flag` is turned on (true), off (false) or not mentioned.
    pub fn flagState(self: Flags, flag: Flag) ?bool {
        var enable = true;
        for (self.items) |item| {
            if (item.flag) |f| {
                if (f == flag) return enable;
            } else enable = false;
        }
        return null;
    }
};

pub const SetFlags = struct { span: Span, flags: Flags };
